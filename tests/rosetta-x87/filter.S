/* i386 thiscall: ECX=filter, [ESP+4]=input, ST(0)=result, callee pops 4.
 * EBX/ESI/EDI/EBP are untouched. XMM0..2/EAX/EDX are caller-saved.
 * Only call the flags-preserving kernel through guarded() in the harness.
 * The raw entry is an intentionally incomplete performance control.
 */
.text
.macro FILTER_BODY input
 movss \input(%esp),%xmm2
 movss %xmm2,%xmm0
 mulss 0x54(%ecx),%xmm0
 movss 0x5c(%ecx),%xmm1
 mulss 0x7c(%ecx),%xmm1
 addss %xmm1,%xmm0
 movss 0x78(%ecx),%xmm1
 movss %xmm1,0x7c(%ecx)
 mulss 0x58(%ecx),%xmm1
 addss %xmm1,%xmm0
 movss %xmm2,0x78(%ecx)
 movss 0x18(%ecx),%xmm1
 mulss 0x38(%ecx),%xmm1
 subss %xmm1,%xmm0
 movss 0x34(%ecx),%xmm1
 movss %xmm1,0x38(%ecx)
 mulss 0x14(%ecx),%xmm1
 subss %xmm1,%xmm0
 movss %xmm0,0x34(%ecx)
 mulss 0x08(%ecx),%xmm0
 movss %xmm0,\input(%esp)
.endm

/* Incomplete performance control: omits x87 exception flags. */
.globl _filter_sse
_filter_sse:
 subl $12,%esp
 fnstcw 4(%esp)
 stmxcsr 0(%esp)
 movl 0(%esp),%eax
 andl $0xffff1fbf,%eax
 movzwl 4(%esp),%edx
 andl $0xc00,%edx
 shll $3,%edx
 orl %edx,%eax
 movl %eax,8(%esp)
 ldmxcsr 8(%esp)
 FILTER_BODY 16
 ldmxcsr 0(%esp)
 addl $12,%esp
 flds 4(%esp)
 ret $4

/* Save MXCSR, use x87 rounding with masked SSE exceptions and gradual
 * underflow, then merge newly raised exception bits into the x87 environment.
 * fnstenv masks x87 exceptions; fldenv restores the entire saved control word.
 * 0: saved MXCSR; 4: x87 CW; 8: working MXCSR; 16..43: x87 environment.
 */
.globl _filter_sse_flags
_filter_sse_flags:
 subl $44,%esp
 fnstcw 4(%esp)
 stmxcsr 0(%esp)
 movl 0(%esp),%eax
 andl $0xffff1f80,%eax
 orl $0x1f80,%eax
 movzwl 4(%esp),%edx
 andl $0xc00,%edx
 shll $3,%edx
 orl %edx,%eax
 movl %eax,8(%esp)
 ldmxcsr 8(%esp)
 FILTER_BODY 48
 fnstenv 16(%esp)
 stmxcsr 8(%esp)
 movl 8(%esp),%eax
 andl $0x3f,%eax
 orw %ax,20(%esp)
 fldenv 16(%esp)
 ldmxcsr 0(%esp)
 addl $44,%esp
 flds 4(%esp)
 ret $4
