// mmatrix_patch.h

// converted for shmupmame, original code by:

/*
 * Mars Matrix Improvement v1.0.0
 *
 * Planned and developed by Alex "trap15" Marshall in 2025. Released on 25th anniversary.
 * email: trap15@raidenii.net | web: http://daifukkat.su/ | twitter: @trap0xf
 * Official website: http://daifukkat.su/hacks/mmatrx/
 * Source code: http://bitbucket.org/trap15/mmatrix_unfuck/
 *
*/

#ifndef MMATRIX_PATCH_H
#define MMATRIX_PATCH_H

#include "patch_asm.h"

inline void mmatrix_apply_patch(uint8_t *rom_68k, uint16_t *decrypted_opcodes,
                                uint8_t *rom_z80)
{
    M68kEmitter a(rom_68k, decrypted_opcodes);
    constexpr uint32_t HW_IO_IN0     = 0x804000;
    constexpr uint32_t HW_IO_IN0_LO  = 0x804001;
    constexpr uint32_t HW_IO_IN2     = 0x804020;
    constexpr uint32_t HW_IO_DSWA    = 0x8040B0;

    constexpr uint32_t v_inp_p1_now  = 0xFFB074;
    // constexpr uint32_t v_inp_p2_now  = 0xFFB076;
    constexpr uint32_t v_dswA        = 0xFFB078;
    // constexpr uint32_t v_inp_p1_prev = 0xFFB07C;
    // constexpr uint32_t v_inp_p2_prev = 0xFFB07E;
    constexpr uint32_t v_inp_p1_held = 0xFFB080;
    constexpr uint32_t v_inp_p2_held = 0xFFB084;

    constexpr uint32_t vsync_wait    = 0x151D76;
    constexpr uint32_t obj_update    = 0x152CE6;

    constexpr uint32_t SFX_REG       = 0x618021;

    //  Adjust stack for free RAM
    a.org(0x14F9B2);
    a.lea(addr(0x00FFFFF0), SP);

    //  Fix input lag
    a.org(0x119B9E);
    a.jsr(vsync_wait);
    a.jsr("hw_input_read");
    a.jsr(obj_update);

    a.org(0x119C00);
    a.jsr(vsync_wait);
    a.jsr("hw_input_read");

    a.org(0x1543AE);
    a.jsr("hw_input_read");
    a.jsr_ind(A3);

    //  SFX volume hooks
    a.org(0x153016);
    a.jsr("sfx_reset_tramp_1");

    a.org(0x1605C2);
    a.jsr("sfx_latch_p1");

    a.org(0x1605F0);
    a.jsr("sfx_latch_p2");

    a.org(0x158592);
    a.jsr("sfx_reset_tramp_2");

    //  Better reset
    a.org(0x04);
    a.dc_l("new_initial_pc");

    a.org(0x14F7D0);
    a.move_l(imm(0x00FFFFF0), SP);

    a.org(0x14F888);
    a.move_sp_usp();

    a.org(0x14F90A);
    a.jmp("memtest_check");

    a.org(0x119A80);
    a.jsr("scoretbl_init_skippable");

    a.org(0x156A0A);
    a.jsr("better_warning_btn_check");
    a.btst_imm(0x14, D0);
    a.bne_s(0x156A50);

    a.org(0x156A3A);
    a.jsr("better_warning_btn_check");

    a.org(0x156A5A);
    a.jsr("cookie_set_tramp");

    a.org(0x160044);
    a.jsr("load_hiscore_proper");
    a.nop();
    a.nop();

    //  Date
    a.org(0x156B1C);
    const char date_str[] = "   00/04/12 + 25/04/12    ";
    a.string(date_str, 26);

    // Payloads

    a.org(0x15204A);
    a.label("hw_input_read");

    a.movem_l_predec({D0,D1,D2,D3,A0,A1,A2}, SP);

    a.move_l(addr(HW_IO_DSWA), addr(v_dswA));

    a.move_w(addr(HW_IO_IN2), D0);
    a.ori_w(imm(0xF8), D0);
    a.ror_b(3, D0);

    a.move_b(addr(HW_IO_IN0_LO), D1);
    a.lea(addr(0xFFFFFC), A0);
    a.lea(addr(v_inp_p1_now), A1);
    a.lea(addr(v_inp_p1_held), A2);
    a.move_w(imm(0x000C), D3);
    a.jsr("inpone_proc");

    a.move_b(addr(HW_IO_IN0), D1);
    a.addq_w(2, A0);
    a.addq_w(2, A1);
    a.addq_w(4, A2);
    a.addq_w(5, D3);
    a.jsr("inpone_proc");

    a.movem_l_postinc(SP, {D0,D1,D2,D3,A0,A1,A2});
    a.rts();

    a.org(0x17FE00);
    a.label("inpone_proc");

    a.lsl_w(8, D1);
    a.move_b(D0, D1);
    a.rol_w(8, D1);

    a.btst_reg(D3, D0);
    a.bne_s("inp_no_coin");
    a.bclr_imm(0x0C, D1);

    a.label("inp_no_coin");
    a.subq_w(4, D3);
    a.btst_reg(D3, D0);
    a.bne_s("inp_no_start");
    a.bclr_imm(0x0B, D1);

    a.label("inp_no_start");
    a.not_w(D1);

    a.move_w(D1, D2);
    a.andi_w(imm(0xFF1F), D1);

    a.andi_w(imm(0x08F0), D2);
    a.cmpi_w(imm(0x0870), D2);
    a.bne_s("inp_no_softreset");

    a.jmp(0x14F78E);

    a.label("inp_no_softreset");
    a.btst_imm(4, D2);
    a.bne_s("inp_done_btna");
    a.btst_imm(5, D2);
    a.beq_s("inp_try_btnc");
    a.tst_b(ind(A0));
    a.bne_s("inp_done_none");
    a.bra_s("inp_set_btna");

    a.label("inp_try_btnc");
    a.btst_imm(7, D2);
    a.bne_s("inp_do_btnc");
    a.btst_imm(6, D2);
    a.beq_s("inp_done_none");

    a.label("inp_do_btnc");
    a.tst_b(disp(A0, 1));
    a.beq_s("inp_set_btna");

    a.label("inp_done_none");
    a.subq_b(1, ind(A0));
    a.bcc_s("inp_done_btnb_waiting");
    a.clr_b(ind(A0));

    a.label("inp_done_btnb_waiting");
    a.clr_b(disp(A0, 1));
    a.bra_s("inp_done_end");

    a.label("inp_set_btna");
    a.bset_imm(4, D1);

    a.label("inp_done_btna");
    a.move_w(imm((25 << 8) | 1), ind(A0));

    a.label("inp_done_end");
    a.move_w(D1, ind(A1));
    a.move_w(D1, D2);
    a.and_w(disp(A1, 8), D2);
    a.swap(D2);
    a.move_w(D1, D2);
    a.not_w(D1);
    a.move_w(D1, disp(A1, 8));
    a.move_l(D2, ind(A2));
    a.rts();

    a.label("sfx_latch_p1");
    a.move_b(addr(HW_IO_IN0_LO), D0);
    a.bsr_s("sfx_latch_player");
    a.jmp(0x152232);

    a.label("sfx_latch_p2");
    a.move_b(addr(HW_IO_IN0), D0);
    a.bsr_s("sfx_latch_player");
    a.jmp(0x11A398);

    a.label("sfx_latch_player");
    a.not_b(D0);
    a.andi_b(imm(0x10), D0);
    a.lsr_b(4, D0);
    a.move_b(addr(SFX_REG), D1);
    a.cmp_b(D0, D1);
    a.ble_s("sfx_latch_doit");
    a.move_b(D1, D0);

    a.label("sfx_latch_doit");
    a.move_b(D0, addr(SFX_REG));
    a.rts();

    a.label("sfx_value_latch");
    a.move_b(addr(HW_IO_IN0), D0);
    a.and_b(addr(HW_IO_IN0_LO), D0);
    a.andi_b(imm(0x10), D0);

    a.label("sfx_write");
    a.move_b(D0, addr(SFX_REG));
    a.rts();

    a.label("sfx_reset_tramp_1");
    a.bsr_s("sfx_value_reset");
    a.jmp(0x151E5E);

    a.label("sfx_reset_tramp_2");
    a.bsr_s("sfx_value_reset");
    a.jmp(0x152142);

    a.label("sfx_value_reset");
    a.moveq(0, D0);
    a.bra_s("sfx_write");

    // Better reset

    a.label("new_initial_pc");
    a.moveq(0, D0);
    a.move_l(D0, addr(0xFFFFF0));
    a.jmp(0x14F78E);

    a.label("better_warning_btn_check");
    a.move_l(addr(v_inp_p1_held), D0);
    a.or_l(addr(v_inp_p2_held), D0);
    a.andi_l(imm(0x18100000), D0);
    a.beq_s("warn_btn_zero");
    a.move_l(imm(1 << 20), D0);

    a.label("warn_btn_zero");
    a.rts();

    a.label("cookie_set_tramp");
    a.move_l(imm(0x54524150), addr(0xFFFFF0));
    a.jmp(0x160356);

    a.label("scoretbl_init_skippable");
    a.bsr_s("sfx_value_reset");
    a.cmpi_l(imm(0x54524150), addr(0xFFFFF0));
    a.beq_s("scoretbl_skip");
    a.jsr(0x11A73A);

    a.label("scoretbl_skip");
    a.rts();

    a.label("load_hiscore_proper");
    a.move_l(addr(0xFF0108), D0);
    a.move_w(addr(0xFF010C), D1);
    a.move_l(D0, post(A0));
    a.move_w(D1, post(A0));
    a.rts();

    a.label("memtest_check");
    a.move_l(imm(0xFF0000), A0);
    a.move_l(imm(0xFFFFF0), A1);

    a.cmpi_l(imm(0x54524150), addr(0xFFFFF0));
    a.beq_s("memtest_skip");
    a.moveq(0, D0);
    a.jmp(0x14F916);

    a.label("memtest_skip");
    a.move_l(imm(0xFF0100), A2);

    a.label("memtest_loop1");
    a.move_l(D0, post(A0));
    a.move_l(D0, post(A0));
    a.move_l(D0, post(A0));
    a.move_l(D0, post(A0));
    a.cmpa_w(D0, A3);
    a.cmp_w(D7, D2);
    a.cmpa_w(SP, A5);
    a.cmpa_l(A0, A2);
    a.bne_s("memtest_loop1");

    a.move_l(imm(0xFF0250), A0);

    a.label("memtest_loop2");
    a.move_l(D0, post(A0));
    a.move_l(D0, post(A0));
    a.move_l(D0, post(A0));
    a.move_l(D0, post(A0));
    a.cmpa_w(D0, A3);
    a.cmp_w(D7, D2);
    a.cmpa_w(SP, A5);
    a.cmpa_l(A0, A1);
    a.bne_s("memtest_loop2");

    a.jmp(0x14F930);
    a.finalize();

    //  Audio cpu

    Z80Emitter z(rom_z80);

    z.org(0x1FEC);
    z.ld_a_ix(1);
    z.and_a();
    z.call("volume_writer");
    z.nop();

    z.org(0x7000);
    z.label("volume_writer");

    z.jr_z("vol_no_cut");
    z.ld_a_nn(0xC010);
    z.and_a();
    z.jr_nz("vol_no_cut");

    z.push_de();
    z.ld_d_h();
    z.ld_e_l();
    z.srl_d(); z.rr_e();
    z.and_a();
    z.sbc_hl_de();
    z.srl_d(); z.rr_e();
    z.srl_d(); z.rr_e();
    z.srl_d(); z.rr_e();
    z.add_hl_de();
    z.pop_de();

    z.label("vol_no_cut");
    z.ld_a_l();
    z.ld_nn_a(0xD001);
    z.ld_a_h();
    z.ld_nn_a(0xD000);
    z.ret();

    z.finalize();
}

#endif // MMATRIX_PATCH_H
