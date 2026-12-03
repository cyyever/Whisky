/* Synthetic fixtures. End labels give the decoder exact function bounds. */
.text
.globl _pattern_memory, _pattern_memory_end
_pattern_memory:
 flds 4(%esp)
 fmuls 0(%ecx)
 fadds 4(%ecx)
 fsubs 8(%ecx)
 fstps 4(%esp)
 flds 4(%esp)
 ret $4
_pattern_memory_end:

.globl _pattern_stack, _pattern_stack_end
_pattern_stack:
 flds 4(%esp)
 flds 0(%ecx)
 fld %st(1)
 fmulp %st,%st(2)
 fxch %st(1)
 fadd %st(1),%st
 fsubr %st(1),%st
 fsubrp %st,%st(1)
 fsubrs 8(%ecx)
 fsts 12(%ecx)
 fstps 4(%esp)
 flds 4(%esp)
 ret $4
_pattern_stack_end:

.globl _pattern_transaction, _pattern_transaction_end
_pattern_transaction:
 flds 0(%ecx)
 fadds 4(%esp)
 fsts 0(%ecx)
 fmuls 4(%ecx)
 fstps 4(%esp)
 flds 4(%esp)
 ret $4
_pattern_transaction_end:

.globl _pattern_depth, _pattern_depth_end
_pattern_depth:
 flds 4(%esp)
 fld %st(0)
 fld %st(0)
 fld %st(0)
 fld %st(0)
 fld %st(0)
 fld %st(0)
 fld %st(0)
 faddp %st,%st(7)
 fsubp %st,%st(6)
 fmulp %st,%st(5)
 faddp %st,%st(4)
 fsubrp %st,%st(3)
 faddp %st,%st(2)
 faddp %st,%st(1)
 fstps 0x100(%ecx)
 flds 0x100(%ecx)
 ret $4
_pattern_depth_end:

/* Capture the environment before the caller consumes ST0. No global storage;
 * also used concurrently. The final field records the callee argument address.
 * void capture(fn, object, input, {env[28],value[4],argument_address[4]} *out)
 */
.globl _capture
_capture:
 pushl %ebx
 movl 20(%esp),%ebx
 movl 12(%esp),%ecx
 pushl 16(%esp)
 call *12(%esp)
 fnstenv (%ebx)
 fldenv (%ebx)
 fstps 28(%ebx)
 leal -4(%esp),%eax
 movl %eax,32(%ebx)
 popl %ebx
 ret

/* Deliberately alias the object and stack argument for the transactional
 * fixture. The second object field is 2.0; return (0.125 + 0.125) * 2. */
.globl _call_aliased
_call_aliased:
 subl $8,%esp
 movl $0x40000000,(%esp)
 pushl $0x3e000000
 movl %esp,%ecx
 call *16(%esp)
 addl $8,%esp
 ret
