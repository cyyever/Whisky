/* Single-threaded test helper. The saved stack pointer lets the harness
 * recover even when a candidate gets thiscall's callee-pop rule wrong.
 * Return bits: 0=ESP, 1=EBX, 2=ESI, 3=EDI, 4=EBP, 5=x87 stack balance.
 */
.bss
.align 4
saved_sp: .long 0
saved_env: .space 28
.text
.globl _check_abi
_check_abi:
 pushl %ebx
 pushl %esi
 pushl %edi
 pushl %ebp
 movl %esp,saved_sp
 movl 20(%esp),%eax
 movl 24(%esp),%ecx
 pushl 28(%esp)
 movl $0x12345678,%ebx
 movl $0x23456789,%esi
 movl $0x3456789a,%edi
 movl $0x456789ab,%ebp
 call *%eax
 xorl %eax,%eax
 cmpl saved_sp,%esp
 je 1f
 orl $1,%eax
1:
 movl saved_sp,%esp
 cmpl $0x12345678,%ebx
 je 2f
 orl $2,%eax
2:
 cmpl $0x23456789,%esi
 je 3f
 orl $4,%eax
3:
 cmpl $0x3456789a,%edi
 je 4f
 orl $8,%eax
4:
 cmpl $0x456789ab,%ebp
 je 5f
 orl $16,%eax
5:
 /* A valid result leaves exactly one x87 value. */
 fnstenv saved_env
 fldenv saved_env
 cmpw $0x3fff,saved_env+8
 jne 6f
 movw saved_env+4,%dx
 andw $0x3800,%dx
 cmpw $0x3800,%dx
 je 7f
6:
 orl $32,%eax
7:
 fninit
 popl %ebp
 popl %edi
 popl %esi
 popl %ebx
 ret
