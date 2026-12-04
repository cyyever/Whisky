/*
 * ws2_32 macOS WSAEOPNOTSUPP (10045) regression test — verifies
 * patches/proton-wine/0031-ws2_32-ntdll-server-macos-socket-10045-fixes.patch.
 *
 * Tests the four macOS socket edge cases fixed by patch 0031:
 *   1. UDP connect() to 127.0.0.1 followed by connect() with AF_UNSPEC to
 *      disconnect -> must return 0 (previously WSAEOPNOTSUPP / 10045 on macOS).
 *   2. WSAIoctl(SIO_ADDRESS_LIST_SORT) with 2 IPv4 addresses (both separate
 *      in/out buffers and in-place) -> must return 0 and preserve both
 *      addresses (previously WSAEOPNOTSUPP / 10045).
 *   3. WSAIoctl(SIO_KEEPALIVE_VALS) on a TCP socket -> must return 0.
 *   4. Non-blocking TCP send() to a peer-closed socket -> must NOT return
 *      WSAEOPNOTSUPP (10045).
 *
 * Build (x86_64 llvm-mingw):
 *   vendor/llvm-mingw23/bin/x86_64-w64-mingw32-clang -O2 \
 *       -o /tmp/ws2_32-macos-10045-test.exe scripts/ws2_32-macos-10045-test.c \
 *       -lws2_32
 *
 * Run under installed Wine:
 *   WINEPREFIX=<bottle> ~/Library/Application\ Support/dev.cyyever.Flagon/Libraries/Wine/bin/wine64 \
 *       /tmp/ws2_32-macos-10045-test.exe
 *
 * Exit code 0 = pass, 1 = fail.
 */
#include <winsock2.h>
#include <ws2tcpip.h>
#include <mstcpip.h>
#include <windows.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

static int test_udp_unspec_disconnect(void)
{
    SOCKET s;
    struct sockaddr_in dst;
    struct sockaddr_in unspec;
    int rc, err;

    s = socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP);
    if (s == INVALID_SOCKET) {
        printf("FAIL [udp_disconnect]: socket() failed: %d\n", WSAGetLastError());
        return 1;
    }

    memset(&dst, 0, sizeof(dst));
    dst.sin_family = AF_INET;
    dst.sin_port = htons(9);
    dst.sin_addr.s_addr = htonl(INADDR_LOOPBACK);

    rc = connect(s, (struct sockaddr *)&dst, sizeof(dst));
    if (rc != 0) {
        err = WSAGetLastError();
        printf("FAIL [udp_disconnect]: initial connect(127.0.0.1) failed: %d\n", err);
        closesocket(s);
        return 1;
    }

    memset(&unspec, 0, sizeof(unspec));
    unspec.sin_family = AF_UNSPEC;

    rc = connect(s, (struct sockaddr *)&unspec, sizeof(unspec));
    err = rc ? WSAGetLastError() : 0;
    closesocket(s);

    if (rc != 0) {
        printf("FAIL [udp_disconnect]: connect(AF_UNSPEC) failed: %d (expected 0)\n", err);
        return 1;
    }

    printf("PASS [udp_disconnect]: connect(AF_UNSPEC) returned 0\n");
    return 0;
}

static int test_sio_address_list_sort(void)
{
    SOCKET s;
    struct {
        INT iAddressCount;
        SOCKET_ADDRESS Address[2];
        struct sockaddr_in addrs[2];
    } in_buf, out_buf;
    DWORD ret_bytes = 0;
    int rc, err;

    s = socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP);
    if (s == INVALID_SOCKET) {
        printf("FAIL [address_list_sort]: socket() failed: %d\n", WSAGetLastError());
        return 1;
    }

    memset(&in_buf, 0, sizeof(in_buf));
    memset(&out_buf, 0, sizeof(out_buf));

    in_buf.iAddressCount = 2;
    in_buf.addrs[0].sin_family = AF_INET;
    in_buf.addrs[0].sin_port = htons(80);
    in_buf.addrs[0].sin_addr.s_addr = htonl(0x0a000001); /* 10.0.0.1 */
    in_buf.addrs[1].sin_family = AF_INET;
    in_buf.addrs[1].sin_port = htons(443);
    in_buf.addrs[1].sin_addr.s_addr = htonl(0x7f000001); /* 127.0.0.1 */

    in_buf.Address[0].lpSockaddr = (LPSOCKADDR)&in_buf.addrs[0];
    in_buf.Address[0].iSockaddrLength = sizeof(in_buf.addrs[0]);
    in_buf.Address[1].lpSockaddr = (LPSOCKADDR)&in_buf.addrs[1];
    in_buf.Address[1].iSockaddrLength = sizeof(in_buf.addrs[1]);

    /* Test 1: separate input and output buffers */
    rc = WSAIoctl(s, SIO_ADDRESS_LIST_SORT,
                  &in_buf, sizeof(in_buf),
                  &out_buf, sizeof(out_buf),
                  &ret_bytes, NULL, NULL);
    if (rc != 0) {
        err = WSAGetLastError();
        printf("FAIL [address_list_sort]: separate-buffer WSAIoctl failed: %d\n", err);
        closesocket(s);
        return 1;
    }

    if (out_buf.iAddressCount != 2 || ret_bytes < sizeof(in_buf)) {
        printf("FAIL [address_list_sort]: unexpected count=%d ret_bytes=%lu\n",
               out_buf.iAddressCount, (unsigned long)ret_bytes);
        closesocket(s);
        return 1;
    }

    const struct sockaddr_in *a0 = (const struct sockaddr_in *)out_buf.Address[0].lpSockaddr;
    const struct sockaddr_in *a1 = (const struct sockaddr_in *)out_buf.Address[1].lpSockaddr;
    if (!a0 || !a1 ||
        a0->sin_family != AF_INET || a0->sin_addr.s_addr != htonl(0x0a000001) ||
        a1->sin_family != AF_INET || a1->sin_addr.s_addr != htonl(0x7f000001)) {
        printf("FAIL [address_list_sort]: addresses not preserved in out_buf\n");
        closesocket(s);
        return 1;
    }

    /* Test 2: in-place (Chromium net/dns/address_sorter_win.cc pattern) */
    ret_bytes = 0;
    rc = WSAIoctl(s, SIO_ADDRESS_LIST_SORT,
                  &in_buf, sizeof(in_buf),
                  &in_buf, sizeof(in_buf),
                  &ret_bytes, NULL, NULL);
    if (rc != 0) {
        err = WSAGetLastError();
        printf("FAIL [address_list_sort]: in-place WSAIoctl failed: %d\n", err);
        closesocket(s);
        return 1;
    }

    a0 = (const struct sockaddr_in *)in_buf.Address[0].lpSockaddr;
    a1 = (const struct sockaddr_in *)in_buf.Address[1].lpSockaddr;
    if (in_buf.iAddressCount != 2 || !a0 || !a1 ||
        a0->sin_addr.s_addr != htonl(0x0a000001) ||
        a1->sin_addr.s_addr != htonl(0x7f000001)) {
        printf("FAIL [address_list_sort]: addresses not preserved in-place\n");
        closesocket(s);
        return 1;
    }

    closesocket(s);
    printf("PASS [address_list_sort]: preserved 2 IPv4 addresses (separate + in-place)\n");
    return 0;
}

static int test_sio_keepalive_vals(void)
{
    SOCKET s;
    struct tcp_keepalive ka;
    DWORD ret_bytes = 0;
    int rc, err;

    s = socket(AF_INET, SOCK_STREAM, IPPROTO_TCP);
    if (s == INVALID_SOCKET) {
        printf("FAIL [keepalive_vals]: socket() failed: %d\n", WSAGetLastError());
        return 1;
    }

    ka.onoff = 1;
    ka.keepalivetime = 30000;
    ka.keepaliveinterval = 5000;

    rc = WSAIoctl(s, SIO_KEEPALIVE_VALS,
                  &ka, sizeof(ka),
                  NULL, 0,
                  &ret_bytes, NULL, NULL);
    err = rc ? WSAGetLastError() : 0;
    closesocket(s);

    if (rc != 0) {
        printf("FAIL [keepalive_vals]: WSAIoctl(SIO_KEEPALIVE_VALS) failed: %d\n", err);
        return 1;
    }

    printf("PASS [keepalive_vals]: WSAIoctl(SIO_KEEPALIVE_VALS) returned 0\n");
    return 0;
}

static int test_tcp_send_peer_closed(void)
{
    SOCKET srv = INVALID_SOCKET, cli = INVALID_SOCKET, acc = INVALID_SOCKET;
    struct sockaddr_in addr;
    int addrlen = sizeof(addr);
    u_long nonblock = 1;
    char buf[4096];
    int round, i, rc, err = 0;

    memset(buf, 'A', sizeof(buf));

    for (round = 0; round < 16; round++) {
        srv = socket(AF_INET, SOCK_STREAM, IPPROTO_TCP);
        if (srv == INVALID_SOCKET) {
            printf("FAIL [tcp_send_closed]: listener socket() failed: %d\n", WSAGetLastError());
            return 1;
        }

        memset(&addr, 0, sizeof(addr));
        addr.sin_family = AF_INET;
        addr.sin_port = 0;
        addr.sin_addr.s_addr = htonl(INADDR_LOOPBACK);

        if (bind(srv, (struct sockaddr *)&addr, sizeof(addr)) != 0 ||
            listen(srv, 4) != 0) {
            printf("FAIL [tcp_send_closed]: bind/listen failed: %d\n", WSAGetLastError());
            closesocket(srv);
            return 1;
        }

        addrlen = sizeof(addr);
        if (getsockname(srv, (struct sockaddr *)&addr, &addrlen) != 0) {
            printf("FAIL [tcp_send_closed]: getsockname failed: %d\n", WSAGetLastError());
            closesocket(srv);
            return 1;
        }

        cli = socket(AF_INET, SOCK_STREAM, IPPROTO_TCP);
        if (cli == INVALID_SOCKET) {
            printf("FAIL [tcp_send_closed]: client socket() failed: %d\n", WSAGetLastError());
            closesocket(srv);
            return 1;
        }

        if (connect(cli, (struct sockaddr *)&addr, sizeof(addr)) != 0) {
            printf("FAIL [tcp_send_closed]: connect() failed: %d\n", WSAGetLastError());
            closesocket(cli);
            closesocket(srv);
            return 1;
        }

        acc = accept(srv, NULL, NULL);
        if (acc == INVALID_SOCKET) {
            printf("FAIL [tcp_send_closed]: accept() failed: %d\n", WSAGetLastError());
            closesocket(cli);
            closesocket(srv);
            return 1;
        }

        /* On alternating rounds, force RST with SO_LINGER {1, 0} to exercise
         * both FIN and RST teardown paths on macOS XNU. */
        if (round & 1) {
            struct linger l = { 1, 0 };
            setsockopt(acc, SOL_SOCKET, SO_LINGER, (const char *)&l, sizeof(l));
        }

        ioctlsocket(cli, FIONBIO, &nonblock);
        closesocket(acc);
        closesocket(srv);
        acc = INVALID_SOCKET;
        srv = INVALID_SOCKET;

        for (i = 0; i < 64; i++) {
            rc = send(cli, buf, sizeof(buf), 0);
            if (rc == SOCKET_ERROR) {
                err = WSAGetLastError();
                if (err == WSAEOPNOTSUPP) {
                    printf("FAIL [tcp_send_closed]: send() returned WSAEOPNOTSUPP (10045) on round %d iter %d\n",
                           round, i);
                    closesocket(cli);
                    return 1;
                }
                if (err != WSAEWOULDBLOCK)
                    break;
            }
            Sleep(1);
        }

        closesocket(cli);
        cli = INVALID_SOCKET;
    }

    printf("PASS [tcp_send_closed]: non-blocking send() to peer-closed TCP socket never returned 10045 (last_err=%d)\n",
           err);
    return 0;
}

int main(void)
{
    WSADATA wsa;
    int fails = 0;

    setvbuf(stdout, NULL, _IONBF, 0);  /* Wine loses buffered stdout on exit */

    if (WSAStartup(MAKEWORD(2, 2), &wsa) != 0) {
        printf("FAIL: WSAStartup failed\n");
        return 1;
    }

    fails += test_udp_unspec_disconnect();
    fails += test_sio_address_list_sort();
    fails += test_sio_keepalive_vals();
    fails += test_tcp_send_peer_closed();

    WSACleanup();

    if (fails) {
        printf("OVERALL: FAIL (%d test(s) failed)\n", fails);
        return 1;
    }
    printf("OVERALL: PASS (all 4 tests passed)\n");
    return 0;
}
