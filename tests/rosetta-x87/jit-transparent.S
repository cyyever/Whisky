/* Binary-call adapter: the original leaf uses only x87 and preserves all
 * integer/SIMD registers and flags, including ABI caller-saved registers.
 * One absolute operand is filled by the publisher before execution.
 */
.text
.globl _transparent_start, _transparent_end, _transparent_address
_transparent_start:
 pushfl
 pushal
 subl $160,%esp
 movdqu %xmm0,0(%esp)
 movdqu %xmm1,16(%esp)
 movdqu %xmm2,32(%esp)
 movdqu %xmm3,48(%esp)
 movdqu %xmm4,64(%esp)
 movdqu %xmm5,80(%esp)
 movdqu %xmm6,96(%esp)
 movdqu %xmm7,112(%esp)
 movl 200(%esp),%eax
 pushl %eax
 .byte 0xff,0x15
_transparent_address:
 .long 0
 /* Copy the modified argument back and restore its guest FDP if needed. */
 movl -4(%esp),%eax
 movl %eax,200(%esp)
 fnstenv 128(%esp)
 leal -4(%esp),%eax
 cmpl %eax,148(%esp)
 jne 1f
 leal 200(%esp),%eax
 movl %eax,148(%esp)
1:
 fldenv 128(%esp)
 movdqu 0(%esp),%xmm0
 movdqu 16(%esp),%xmm1
 movdqu 32(%esp),%xmm2
 movdqu 48(%esp),%xmm3
 movdqu 64(%esp),%xmm4
 movdqu 80(%esp),%xmm5
 movdqu 96(%esp),%xmm6
 movdqu 112(%esp),%xmm7
 addl $160,%esp
 popal
 popfl
 ret $4
_transparent_end:

/* Test the additional binary-level contract beyond standard thiscall. */
.globl _capture_full
_capture_full:
 pushl %ebx
 pushl %esi
 pushl %edi
 pushl %ebp
 movl 20(%esp),%ebx
 movl 24(%esp),%esi
 movl 32(%esp),%edi
 movl %esi,%ecx
 pcmpeqd %xmm0,%xmm0
 movaps %xmm0,%xmm1
 movaps %xmm0,%xmm2
 movaps %xmm0,%xmm3
 movaps %xmm0,%xmm4
 movaps %xmm0,%xmm5
 movaps %xmm0,%xmm6
 movaps %xmm0,%xmm7
 movl $0x11223344,%eax
 movl $0x55667788,%edx
 pushl 28(%esp)
 stc
 call *%ebx
 movl %eax,0(%edi)
 movl %ecx,4(%edi)
 movl %edx,8(%edi)
 pushfl
 popl 12(%edi)
 movdqu %xmm0,16(%edi)
 movdqu %xmm1,32(%edi)
 movdqu %xmm2,48(%edi)
 movdqu %xmm3,64(%edi)
 movdqu %xmm4,80(%edi)
 movdqu %xmm5,96(%edi)
 movdqu %xmm6,112(%edi)
 movdqu %xmm7,128(%edi)
 fstps 144(%edi)
 popl %ebp
 popl %edi
 popl %esi
 popl %ebx
 ret
