/* Synthetic 3-level nested x87 reverb/comb/biquad pattern for block-test. */
.text

/* Level 3 (leaf): float __thiscall leaf_biquad(struct reverb_obj *ecx, float x) */
leaf_biquad:
 flds 20(%ecx)         /* b0 */
 fmuls 4(%esp)         /* b0 * x */
 flds 24(%ecx)         /* b1 */
 fmuls 40(%ecx)        /* b1 * x1 */
 faddp %st, %st(1)
 flds 28(%ecx)         /* b2 */
 fmuls 44(%ecx)        /* b2 * x2 */
 faddp %st, %st(1)
 flds 32(%ecx)         /* a1 */
 fmuls 48(%ecx)        /* a1 * y1 */
 fsubrp %st, %st(1)    /* DE E9: st(1) - st(0) */
 flds 36(%ecx)         /* a2 */
 fmuls 52(%ecx)        /* a2 * y2 */
 fsubrp %st, %st(1)
 flds 40(%ecx)         /* x1 -> x2 */
 fstps 44(%ecx)
 flds 4(%esp)          /* x -> x1 */
 fstps 40(%ecx)
 flds 48(%ecx)         /* y1 -> y2 */
 fstps 52(%ecx)
 fsts 48(%ecx)         /* y -> y1 */
 ret $4

/* Level 2 (comb): float __thiscall mid_comb(struct reverb_obj *ecx, float x) */
mid_comb:
 subl $8, %esp
 pushl %esi
 movl %ecx, %esi
 movl 8(%esi), %eax    /* pos */
 subl 4(%esi), %eax    /* pos - delay */
 movl 0(%esi), %ecx    /* buf */
 addl $1, %eax
 andl 12(%esi), %eax   /* & mask */
 pushl %ecx
 flds (%ecx,%eax,4)
 movl %esi, %ecx
 fstps (%esp)
 call leaf_biquad
 fmuls 16(%esi)        /* * feedback */
 fadds 16(%esp)        /* + input x */
 movl 8(%esi), %eax
 movl 0(%esi), %edx
 addl $1, %eax
 andl 12(%esi), %eax
 movl %eax, 8(%esi)
 fsts (%edx,%eax,4)
 popl %esi
 addl $8, %esp
 ret $4

/* Level 1 (top): void __stdcall test_reverb_step(void *obj, float in, float *o0, float *o1) */
.globl _test_reverb_step@16
_test_reverb_step@16:
 subl $16, %esp
 pushl %esi
 pushl %edi
 /* Stack layout: [esp+0]=edi, [esp+4]=esi, [esp+8..23]=locals, [esp+24]=ret,
  * [esp+28]=obj, [esp+32]=in, [esp+36]=o0, [esp+40]=o1 */
 movl 28(%esp), %esi   /* obj */
 movl 36(%esp), %edi   /* o0 */
 pushl %ecx
 flds 36(%esp)         /* input */
 fstps (%esp)
 movl %esi, %ecx
 call mid_comb
 fstps 8(%esp)         /* t0 (local) */
 pushl %ecx
 flds 12(%esp)         /* t0 (shifted +4 by pushl %ecx) */
 fstps (%esp)
 movl %esi, %ecx
 call mid_comb
 fstps 12(%esp)        /* t1 (local) */
 flds 8(%esp)
 fmull gain_const
 flds 12(%esp)
 faddp %st, %st(1)
 fstps (%edi)          /* *o0 = t0 * 0.75 + t1 */
 flds (%edi)
 fchs
 movl 40(%esp), %eax   /* o1 */
 fstps (%eax)          /* *o1 = -(*o0) */
 popl %edi
 popl %esi
 addl $16, %esp
 ret $16

/* Counted x87 gain-accumulate loop:
 * void __cdecl test_mix_loop(float *dst, const float *src, uint32_t n, float gain)
 * Tests internal JCC/back-edge loop with live x87 stack value across iterations. */
.globl _test_mix_loop
_test_mix_loop:
 movl 12(%esp), %edx   /* n */
 testl %edx, %edx
 jbe .Lmix_done
 flds 16(%esp)         /* st(0) = gain */
 movl 4(%esp), %eax    /* dst */
 movl 8(%esp), %ecx    /* src */
.Lmix_top:
 flds (%ecx)
 fmul %st(1), %st
 fadds (%eax)
 fstps (%eax)
 addl $4, %ecx
 addl $4, %eax
 subl $1, %edx
 jne .Lmix_top
 fstp %st(0)
.Lmix_done:
 ret

/* Regression test for FSTP m32 + FLD m32 peephole when freed reg != top reg.
 * void __cdecl test_peephole_xmm_order(float *out, float a, float b)
 * Expects out[0] = a + b, out[1] = a. */
.globl _test_peephole_xmm_order
_test_peephole_xmm_order:
 movl 4(%esp), %eax
 flds 8(%esp)          /* st0 = a (xmm0) */
 flds 12(%esp)         /* st0 = b (xmm1), st1 = a (xmm0) */
 fxch %st(1)           /* st0 = a (xmm0), st1 = b (xmm1) */
 fstps 4(%eax)         /* stores a to out[1], pops xmm0; st0 = b (xmm1) */
 flds 4(%eax)          /* peephole must push into xmm0, not clobber xmm1 */
 faddp %st, %st(1)     /* a + b */
 fstps (%eax)          /* out[0] = a + b */
 ret

/* Regression test for EFLAGS preservation across an inlined call rel32.
 * void __cdecl test_call_preserves_eflags(float *out, int flag, float x)
 * Expects *out = flag ? (x*x + x) : (x*x - x). */
eflags_leaf:
 flds 4(%esp)
 fmuls 4(%esp)
 ret $4

.globl _test_call_preserves_eflags
_test_call_preserves_eflags:
 movl 4(%esp), %eax
 movl 8(%esp), %ecx
 movl 12(%esp), %edx
 pushl %edx            /* arg x */
 testl %ecx, %ecx      /* sets ZF when flag == 0 */
 call eflags_leaf      /* inlined: must preserve ZF */
 je .Leflags_zero
 fadds 12(%esp)
 jmp .Leflags_store
.Leflags_zero:
 fsubs 12(%esp)
.Leflags_store:
 fstps (%eax)
 ret

/* Frame-pointer function with locals + caller args + mov esp, ebp; pop ebp; ret $8.
 * void __thiscall test_ebp_frame_args(const float *ecx_mat, float *out, const float *in) */
.globl _test_ebp_frame_args@8
_test_ebp_frame_args@8:
 pushl %ebp
 movl %esp, %ebp
 subl $16, %esp
 movl 12(%ebp), %eax    /* in */
 flds (%eax)
 fstps -4(%ebp)         /* local x */
 flds 4(%eax)
 fstps -8(%ebp)         /* local y */
 flds (%ecx)
 fmuls -4(%ebp)
 flds 4(%ecx)
 fmuls -8(%ebp)
 faddp %st, %st(1)
 fadds 8(%ecx)
 movl 8(%ebp), %edx     /* out */
 fstps (%edx)
 flds 12(%ecx)
 fmuls -4(%ebp)
 flds 16(%ecx)
 fmuls -8(%ebp)
 faddp %st, %st(1)
 fadds 20(%ecx)
 fstps 4(%edx)
 movl %ebp, %esp
 popl %ebp
 ret $8

/* Frame-pointer function with leave; ret epilogue.
 * void __cdecl test_ebp_leave_ret(float *out, float a, float b) */
.globl _test_ebp_leave_ret
_test_ebp_leave_ret:
 pushl %ebp
 movl %esp, %ebp
 subl $8, %esp
 flds 12(%ebp)
 fmuls 16(%ebp)
 fstps -4(%ebp)
 flds -4(%ebp)
 fadds 12(%ebp)
 movl 8(%ebp), %eax
 fstps (%eax)
 leave
 ret

/* x87 comparison + FABS + FSQRT differential test:
 * void __cdecl test_x87_cmp_ops(float *out, float a, float b)
 *   out[0] = (a > b) ? fabs(a - b) : sqrt(fabs(a) + fabs(b))
 *   out[1] = (a == b) ? 1.0f : 0.0f  (via fucompp + fnstsw ax + test ah, 0x44 + jp)
 *   out[2] = (a > b) ? 2.0f : -1.0f  (via fcomip + ja) */
.globl _test_x87_cmp_ops
_test_x87_cmp_ops:
 pushl %ebp
 movl %esp, %ebp
 movl 8(%ebp), %eax
 flds 16(%ebp)          /* st1 = b */
 flds 12(%ebp)          /* st0 = a */
 fcom %st(1)
 fnstsw %ax
 testb $0x41, %ah
 jne .Lcmp_not_gt
 fsubp %st, %st(1)      /* st0 = b - a; wait: de e9 is st(1)-st(0)=b-a */
 fabs
 jmp .Lcmp_s0
.Lcmp_not_gt:
 fabs
 fxch %st(1)
 fabs
 fxch %st(1)
 faddp %st, %st(1)
 fsqrt
.Lcmp_s0:
 movl 8(%ebp), %edx
 fstps (%edx)
 /* out[1]: equality via fucompp + fnstsw ax + test ah, 0x44 + jp */
 flds 16(%ebp)
 flds 12(%ebp)
 fucompp
 fnstsw %ax
 testb $0x44, %ah
 jp .Lcmp_neq
 fld1
 jmp .Lcmp_s1
.Lcmp_neq:
 fldz
.Lcmp_s1:
 fstps 4(%edx)
 /* out[2]: fcomip + ja */
 flds 16(%ebp)
 flds 12(%ebp)
 fcomip %st(1), %st
 fstp %st(0)
 ja .Lcmp_ja
 fld1
 fchs
 jmp .Lcmp_s2
.Lcmp_ja:
 fld1
 fadd %st(0), %st
.Lcmp_s2:
 fstps 8(%edx)
 popl %ebp
 ret

/* FILD m32 + 0F B6 (movzx) + IMUL imm8 + INC/DEC + AND EAX, imm32 test:
 * void __cdecl test_fild_and_gpr0f(float *dst, const uint8_t *lut, const int32_t *vals, uint32_t n) */
.globl _test_fild_and_gpr0f
_test_fild_and_gpr0f:
 pushl %ebp
 movl %esp, %ebp
 pushl %esi
 pushl %edi
 movl 20(%ebp), %ecx    /* n */
 testl %ecx, %ecx
 jbe .Lfild_done
 movl 8(%ebp), %edi     /* dst */
 movl 12(%ebp), %esi    /* lut */
 movl 16(%ebp), %edx    /* vals */
.Lfild_loop:
 movzbl (%esi), %eax
 andl $0x0f, %eax
 imull $3, %eax, %eax
 incl %eax
 fildl (%edx)           /* st0 = (double)vals[i] */
 fadds (%edi)           /* + dst[i] */
 movl %eax, (%edx)      /* reuse scratch */
 fildl (%edx)           /* st0 = (double)((lut[i]&15)*3 + 1) */
 fmulp %st, %st(1)
 fstps (%edi)
 incl %esi
 addl $4, %edx
 addl $4, %edi
 decl %ecx
 jne .Lfild_loop
.Lfild_done:
 popl %edi
 popl %esi
 popl %ebp
 ret

.section .rdata,"dr"
.align 8
gain_const:
 .double 0.75
