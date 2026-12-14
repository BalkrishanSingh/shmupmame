// patch_asm.h — 68000 & Z80 micro assemblers for MAME driver patches.
//
// Usage:
//   M68kEmitter a(rom, decrypted);
//   a.org(0x15204A);
//   a.label("hw_input_read");
//   a.movem_l_predec({D0,D1,D2,D3,A0,A1,A2}, SP);
//   a.move_l(addr(0x8040B0), addr(0xFFB078));
//   ...
//   a.bne_s("no_coin");
//   ...
//   a.label("no_coin");
//   ...
//   a.finalize();   // resolves all forward branch references

#ifndef PATCH_ASM_H
#define PATCH_ASM_H

#include <cstdint>
#include <cstring>
#include <cassert>
#include <string>
#include <vector>
#include <unordered_map>
#include <initializer_list>
#include <algorithm>

struct Dn   { uint8_t r; };   // Data register
struct An   { uint8_t r; };   // Address register
struct Ind  { uint8_t r; };   // (An)
struct Post { uint8_t r; };   // (An)+
struct Pre  { uint8_t r; };   // -(An)
struct Disp { uint8_t r; int16_t d; }; // d16(An)
struct Abs  { uint32_t a; };  // Absolute long
struct Imm  { uint32_t v; };  // Immediate

constexpr Dn D0{0}, D1{1}, D2{2}, D3{3}, D4{4}, D5{5}, D6{6}, D7{7};
constexpr An A0{0}, A1{1}, A2{2}, A3{3}, A4{4}, A5{5}, A6{6}, SP{7};

// EA constructors
inline Ind  ind(An a)                 { return {a.r}; }
inline Post post(An a)                { return {a.r}; }
inline Pre  pre(An a)                 { return {a.r}; }
inline Disp disp(An a, int16_t d)     { return {a.r, d}; }
inline Abs  addr(uint32_t a)           { return {a}; }
inline Imm  imm(uint32_t v)           { return {v}; }

// Combined register type for MOVEM lists
struct Reg {
    bool is_addr;
    uint8_t r;
    Reg(Dn d) : is_addr(false), r(d.r) {}
    Reg(An a) : is_addr(true),  r(a.r) {}
};

class M68kEmitter {
    uint8_t  *rom_;
    uint16_t *dec_;
    uint32_t  pc_ = 0;

    std::unordered_map<std::string, uint32_t> labels_;

    struct Fixup {
        enum Type { BYTE_DISP, WORD_DISP, LONG_ADDR };
        uint32_t    instr_addr;   // address of the instruction word
        std::string label;
        Type        type;
    };
    std::vector<Fixup> fixups_;

    void write_word(uint32_t addr, uint16_t val) {
        rom_[addr]     = val >> 8;
        rom_[addr + 1] = val & 0xff;
        if (dec_) dec_[addr / 2] = val;
    }

    // Resolve a label; if not yet defined, register a fixup and return 0.
    uint32_t resolve_or_fixup(const std::string &lbl, Fixup::Type type, uint32_t fixup_addr) {
        auto it = labels_.find(lbl);
        if (it != labels_.end()) return it->second;
        fixups_.push_back({fixup_addr, lbl, type});
        return 0;
    }

public:
    M68kEmitter(uint8_t *rom, uint16_t *decrypted)
        : rom_(rom), dec_(decrypted) {}

    void     org(uint32_t addr) { pc_ = addr; }
    uint32_t pc() const         { return pc_; }

    void label(const std::string &name) {
        assert(labels_.find(name) == labels_.end() && "Duplicate label");
        labels_[name] = pc_;
    }

    // Raw emit
    void w(uint16_t val)  { write_word(pc_, val); pc_ += 2; }
    void l(uint32_t val)  { w(val >> 16); w(val & 0xffff); }
    void dc_w(uint16_t v) { w(v); }
    void dc_l(uint32_t v) { l(v); }
    void dc_l(const std::string &lbl) { emit_label_long(lbl); } // 32-bit label ref (e.g. reset vector)

    // Branches (displacement auto-computed)
    //
    // .s variants: single-word, signed 8-bit displacement.
    // .w variant : two-word, signed 16-bit displacement.
    // Displacement is relative to PC after the first instruction word (pc+2).

    void bra_s(const std::string &lbl) { emit_branch_s(0x60, lbl); }
    void bne_s(const std::string &lbl) { emit_branch_s(0x66, lbl); }
    void beq_s(const std::string &lbl) { emit_branch_s(0x67, lbl); }
    void bcc_s(const std::string &lbl) { emit_branch_s(0x64, lbl); }
    void bsr_s(const std::string &lbl) { emit_branch_s(0x61, lbl); }
    void ble_s(const std::string &lbl) { emit_branch_s(0x6F, lbl); }

    void bne_w(const std::string &lbl) { emit_branch_w(0x66, lbl); }
    void beq_w(const std::string &lbl) { emit_branch_w(0x67, lbl); }

    // Branches to absolute addresses (for patching inline code)
    void bne_s(uint32_t target) { emit_branch_s_abs(0x66, target); }
    void beq_s(uint32_t target) { emit_branch_s_abs(0x67, target); }

    // JMP / JSR
    void jsr(uint32_t addr)             { w(0x4EB9); l(addr); }
    void jsr(const std::string &lbl)    { w(0x4EB9); emit_label_long(lbl); }
    void jsr_ind(An a)                  { w(0x4E90 | a.r); }
    void jmp(uint32_t addr)             { w(0x4EF9); l(addr); }
    void jmp(const std::string &lbl)    { w(0x4EF9); emit_label_long(lbl); }
    void rts()                          { w(0x4E75); }
    void nop()                          { w(0x4E71); }

    // MOVEM

    // movem.l <regs>,-(An)
    void movem_l_predec(std::initializer_list<Reg> regs, An a) {
        w(0x48E0 | a.r);           // MOVEM.L to -(An)  [size=.l, bit 6 set]
        w(movem_mask_predec(regs));
    }

    // movem.l (An)+,<regs>
    void movem_l_postinc(An a, std::initializer_list<Reg> regs) {
        w(0x4CD8 | a.r);           // MOVEM.L from (An)+
        w(movem_mask_postinc(regs));
    }

    // MOVE
    //
    // MOVE word format:  00 ss ddd DDD MMM sss
    //   ss: 01=.b, 11=.w, 10=.l
    //   ddd/DDD = dst reg/mode,  MMM/sss = src mode/reg

    // MOVE.L variants
    void move_l(Abs  src, Abs  dst) { emit_move(0x2, 7,1, 7,1); l(src.a); l(dst.a); }
    void move_l(Abs  src, Dn   dst) { emit_move(0x2, 0,dst.r, 7,1); l(src.a); }
    void move_l(Dn   src, Abs  dst) { emit_move(0x2, 7,1, 0,src.r); l(dst.a); }
    void move_l(Imm  src, Abs  dst) { emit_move(0x2, 7,1, 7,4); l(src.v); l(dst.a); }
    void move_l(Imm  src, Dn   dst) { emit_move(0x2, 0,dst.r, 7,4); l(src.v); }
    void move_l(Imm  src, An   dst) { emit_move(0x2, 1,dst.r, 7,4); l(src.v); }  // MOVEA.L
    void move_l(Dn   src, Ind  dst) { emit_move(0x2, 2,dst.r, 0,src.r); }
    void move_l(Dn   src, Post dst) { emit_move(0x2, 3,dst.r, 0,src.r); }        // (An)+
    void move_l(An   src, An   dst) { emit_move(0x2, 1,dst.r, 1,src.r); }        // MOVEA.L An,An

    // Special: move.l SP,USP ,  MOVE USP instruction (privileged)
    void move_sp_usp()              { w(0x4E67); }  // MOVE A7,USP

    // MOVE.W variants
    void move_w(Abs  src, Dn   dst) { emit_move(0x3, 0,dst.r, 7,1); l(src.a); }
    void move_w(Imm  src, Dn   dst) { emit_move(0x3, 0,dst.r, 7,4); w(src.v); }
    void move_w(Dn   src, Dn   dst) { emit_move(0x3, 0,dst.r, 0,src.r); }
    void move_w(Dn   src, Ind  dst) { emit_move(0x3, 2,dst.r, 0,src.r); }
    void move_w(Dn   src, Post dst) { emit_move(0x3, 3,dst.r, 0,src.r); }
    void move_w(Dn   src, Disp dst) { emit_move(0x3, 5,dst.r, 0,src.r); w(dst.d); }
    void move_w(Imm  src, Ind  dst) { emit_move(0x3, 2,dst.r, 7,4); w(src.v); }

    // MOVE.B variants
    void move_b(Abs  src, Dn   dst) { emit_move(0x1, 0,dst.r, 7,1); l(src.a); }
    void move_b(Dn   src, Dn   dst) { emit_move(0x1, 0,dst.r, 0,src.r); }
    void move_b(Dn   src, Abs  dst) { emit_move(0x1, 7,1, 0,src.r); l(dst.a); }

    // LEA
    void lea(Abs src, An dst) { w(0x41F9 | (dst.r << 9)); l(src.a); }

    // lea (abs.l),SP  (common for stack init)
    void lea_sp(uint32_t a) { lea(addr(a), SP); }

    // Immediate arithmetic: ORI / ANDI / CMPI / SUBI / ADDI

    // ORI
    void ori_w(Imm src, Dn dst) { w(0x0040 | dst.r); w(src.v); }

    // ANDI
    void andi_b(Imm src, Dn dst) { w(0x0200 | dst.r); w(src.v & 0xFF); }
    void andi_w(Imm src, Dn dst) { w(0x0240 | dst.r); w(src.v); }
    void andi_l(Imm src, Dn dst) { w(0x0280 | dst.r); l(src.v); }

    // CMPI — size encoded correctly in the opcode
    void cmpi_w(Imm src, Dn dst)  { w(0x0C40 | dst.r); w(src.v); }
    void cmpi_l(Imm src, Abs dst) { w(0x0CB9); l(src.v); l(dst.a); }  // CMPI.L #imm,abs.l

    // ADDQ / SUBQ
    //
    // data field: 1-7 direct, 0 means 8.

    void addq_w(int n, An dst) { w(0x5048 | (q3(n)<<9) | dst.r); }
    void addq_w(int n, Dn dst) { w(0x5040 | (q3(n)<<9) | dst.r); }
    void subq_w(int n, Dn dst) { w(0x5140 | (q3(n)<<9) | dst.r); }
    void subq_b(int n, Ind dst){ w(0x5110 | (q3(n)<<9) | dst.r); }  // subq.b #n,(An)

    // Shifts & Rotates
    //
    // 1110 ccc d ss 0 tt rrr
    //   ccc = count (0=8),  d = 0:right 1:left,  ss = size,  tt = type

    void lsl_w(int cnt, Dn dst) { emit_shift(cnt, true,  1, 0x01, dst); }
    void lsr_b(int cnt, Dn dst) { emit_shift(cnt, false, 0, 0x01, dst); }
    void ror_b(int cnt, Dn dst) { emit_shift(cnt, false, 0, 0x03, dst); }
    void rol_w(int cnt, Dn dst) { emit_shift(cnt, true,  1, 0x03, dst); }

    // Bit operations (immediate bit#)
    //
    // 0000 1000 tt mmm rrr,  then bit# word
    //   tt: 00=BTST, 01=BCHG, 10=BCLR, 11=BSET

    void btst_imm(int bit, Dn dst)  { w(0x0800 | dst.r); w(bit); }
    void bchg_imm(int bit, Dn dst)  { w(0x0840 | dst.r); w(bit); }
    void bclr_imm(int bit, Dn dst)  { w(0x0880 | dst.r); w(bit); }
    void bset_imm(int bit, Dn dst)  { w(0x08C0 | dst.r); w(bit); }

    // Bit operations (register bit#)
    // 0000 rrr 1tt mmm sss
    void btst_reg(Dn bitreg, Dn dst)  { w(0x0100 | (bitreg.r<<9) | dst.r); }

    // Unary: NOT / CLR / TST / SWAP / EXT

    void not_w(Dn dst) { w(0x4640 | dst.r); }
    void not_b(Dn dst) { w(0x4600 | dst.r); }

    void clr_b(Ind dst)  { w(0x4210 | dst.r); }
    void clr_b(Disp dst) { w(0x4228 | dst.r); w(dst.d); }

    void tst_b(Ind dst)  { w(0x4A10 | dst.r); }
    void tst_b(Disp dst) { w(0x4A28 | dst.r); w(dst.d); }

    void swap(Dn dst)    { w(0x4840 | dst.r); }

    // MOVEQ
    void moveq(int8_t val, Dn dst) { w(0x7000 | (dst.r << 9) | (val & 0xFF)); }

    // CMP / CMPA

    void cmp_b(Dn src, Dn dst)   { w(0xB000 | (dst.r<<9) | src.r); }
    void cmp_w(Dn src, Dn dst)   { w(0xB040 | (dst.r<<9) | src.r); }   // CMP.W Dn,Dn
    void cmpa_w(Dn src, An dst)  { w(0xB0C0 | (dst.r<<9) | src.r); }   // CMPA.W Dn,An
    void cmpa_w(An src, An dst)  { w(0xB0C8 | (dst.r<<9) | src.r); }   // CMPA.W An,An
    void cmpa_l(An src, An dst)  { w(0xB1C8 | (dst.r<<9) | src.r); }   // CMPA.L An,An

    // AND / OR

    void and_w(Disp src, Dn dst) { w(0xC068 | (dst.r<<9) | src.r); w(src.d); }
    void and_b(Abs  src, Dn dst) { w(0xC039 | (dst.r<<9)); l(src.a); }
    void or_l(Abs   src, Dn dst) { w(0x80B9 | (dst.r<<9)); l(src.a); }

    // Finalize: resolve all forward references

    void finalize() {
        for (auto &f : fixups_) {
            auto it = labels_.find(f.label);
            assert(it != labels_.end() && "Unresolved label");
            uint32_t target = it->second;

            switch (f.type) {
                case Fixup::BYTE_DISP: {
                    int32_t disp = (int32_t)target - (int32_t)(f.instr_addr + 2);
                    assert(disp >= -128 && disp <= 127 && "Byte branch out of range");
                    // Patch low byte of instruction word
                    uint8_t hi = rom_[f.instr_addr];
                    write_word(f.instr_addr, (hi << 8) | (disp & 0xFF));
                    break;
                }
                case Fixup::WORD_DISP: {
                    int32_t disp = (int32_t)target - (int32_t)(f.instr_addr + 2);
                    assert(disp >= -32768 && disp <= 32767 && "Word branch out of range");
                    write_word(f.instr_addr + 2, disp & 0xFFFF);
                    break;
                }
                case Fixup::LONG_ADDR: {
                    write_word(f.instr_addr, target >> 16);
                    write_word(f.instr_addr + 2, target & 0xFFFF);
                    break;
                }
            }
        }
        fixups_.clear();
    }

    // Utilities

    // Write raw string data
    void string(const char *s, size_t len) {
        for (size_t i = 0; i + 1 < len; i += 2)
            w(((uint8_t)s[i] << 8) | (uint8_t)s[i + 1]);
        if (len & 1) w((uint8_t)s[len - 1] << 8);  // pad odd byte
    }

private:
    // MOVE opcode word
    void emit_move(int sz, int dm, int dr, int sm, int sr) {
        w((sz << 12) | (dr << 9) | (dm << 6) | (sm << 3) | sr);
    }

    // Shift/rotate
    void emit_shift(int count, bool left, int size, int type, Dn reg) {
        w(0xE000 | ((count & 7) << 9) | (left ? 0x100 : 0)
          | (size << 6) | (type << 3) | reg.r);
    }

    // Quick field: 1-7 direct, 8, 0
    static int q3(int n) { return n & 7; }

    // Branch helpers
    void emit_branch_s(uint8_t cc, const std::string &lbl) {
        uint32_t iaddr = pc_;
        auto it = labels_.find(lbl);
        if (it != labels_.end()) {
            int32_t disp = (int32_t)it->second - (int32_t)(iaddr + 2);
            assert(disp >= -128 && disp <= 127);
            w((cc << 8) | (disp & 0xFF));
        } else {
            fixups_.push_back({iaddr, lbl, Fixup::BYTE_DISP});
            w(cc << 8);
        }
    }

    void emit_branch_w(uint8_t cc, const std::string &lbl) {
        uint32_t iaddr = pc_;
        w(cc << 8);  // opcode with 0x00 displacement, word-sized
        auto it = labels_.find(lbl);
        if (it != labels_.end()) {
            int32_t disp = (int32_t)it->second - (int32_t)(iaddr + 2);
            assert(disp >= -32768 && disp <= 32767);
            w(disp & 0xFFFF);
        } else {
            fixups_.push_back({iaddr, lbl, Fixup::WORD_DISP});
            w(0);
        }
    }

    void emit_branch_s_abs(uint8_t cc, uint32_t target) {
        int32_t disp = (int32_t)target - (int32_t)(pc_ + 2);
        assert(disp >= -128 && disp <= 127 && "Absolute branch out of .s range");
        w((cc << 8) | (disp & 0xFF));
    }

    // Emit a 32-bit label reference (for jsr/jmp label targets)
    void emit_label_long(const std::string &lbl) {
        uint32_t addr = pc_;
        auto it = labels_.find(lbl);
        if (it != labels_.end()) {
            l(it->second);
        } else {
            fixups_.push_back({addr, lbl, Fixup::LONG_ADDR});
            l(0);
        }
    }

    // MOVEM mask for predecrement: bit order is reversed
    // bit 15 = D0, ..., bit 8 = D7, bit 7 = A0, ..., bit 0 = A7
    static uint16_t movem_mask_predec(std::initializer_list<Reg> regs) {
        uint16_t mask = 0;
        for (auto &r : regs) {
            if (r.is_addr) mask |= (1 << (15 - (8 + r.r)));  // A0→bit7, A7→bit0
            else           mask |= (1 << (15 - r.r));         // D0→bit15, D7→bit8
        }
        return mask;
    }

    // MOVEM mask for postincrement: normal bit order
    // bit 0 = D0, ..., bit 7 = D7, bit 8 = A0, ..., bit 15 = A7
    static uint16_t movem_mask_postinc(std::initializer_list<Reg> regs) {
        uint16_t mask = 0;
        for (auto &r : regs) {
            if (r.is_addr) mask |= (1 << (8 + r.r));
            else           mask |= (1 << r.r);
        }
        return mask;
    }
};


class Z80Emitter {
    uint8_t  *rom_;
    uint32_t  pc_ = 0;

    std::unordered_map<std::string, uint32_t> labels_;

    struct Fixup {
        enum Type { REL8, ABS16 };
        uint32_t    addr;
        std::string label;
        Type        type;
    };
    std::vector<Fixup> fixups_;

public:
    Z80Emitter(uint8_t *rom) : rom_(rom) {}

    void     org(uint32_t addr) { pc_ = addr; }
    uint32_t pc() const         { return pc_; }

    void label(const std::string &name) {
        assert(labels_.find(name) == labels_.end());
        labels_[name] = pc_;
    }

    // Raw byte emit
    void b(uint8_t val) { rom_[pc_++] = val; }

    // LD A,(IX+d)
    void ld_a_ix(int8_t d)    { b(0xDD); b(0x7E); b(d); }

    // AND A
    void and_a()              { b(0xA7); }

    // CALL nn
    void call(uint16_t addr)  { b(0xCD); b(addr & 0xFF); b(addr >> 8); }
    void call(const std::string &lbl) {
        b(0xCD);
        auto it = labels_.find(lbl);
        if (it != labels_.end()) {
            b(it->second & 0xFF); b(it->second >> 8);
        } else {
            fixups_.push_back({pc_, lbl, Fixup::ABS16});
            b(0); b(0);
        }
    }

    // NOP
    void nop()                { b(0x00); }

    // JR Z,d  /  JR NZ,d
    void jr_z(const std::string &lbl)  { emit_jr(0x28, lbl); }
    void jr_nz(const std::string &lbl) { emit_jr(0x20, lbl); }

    // LD A,(nn)
    void ld_a_nn(uint16_t addr) { b(0x3A); b(addr & 0xFF); b(addr >> 8); }

    // LD (nn),A
    void ld_nn_a(uint16_t addr) { b(0x32); b(addr & 0xFF); b(addr >> 8); }

    // LD A,L / LD A,H
    void ld_a_l()               { b(0x7D); }
    void ld_a_h()               { b(0x7C); }

    // PUSH DE / POP DE
    void push_de()              { b(0xD5); }
    void pop_de()               { b(0xD1); }

    // LD D,H / LD E,L
    void ld_d_h()               { b(0x54); }
    void ld_e_l()               { b(0x5D); }

    // SRL D / RR E
    void srl_d()                { b(0xCB); b(0x3A); }
    void rr_e()                 { b(0xCB); b(0x1B); }

    // AND A (clear carry for SBC)
    // (already defined above as and_a)

    // SBC HL,DE
    void sbc_hl_de()            { b(0xED); b(0x52); }

    // ADD HL,DE
    void add_hl_de()            { b(0x19); }

    // RET
    void ret()                  { b(0xC9); }

    // Finalize

    void finalize() {
        for (auto &f : fixups_) {
            auto it = labels_.find(f.label);
            assert(it != labels_.end() && "Unresolved Z80 label");
            uint32_t target = it->second;

            switch (f.type) {
                case Fixup::REL8: {
                    // Displacement relative to byte AFTER the displacement byte
                    int32_t disp = (int32_t)target - (int32_t)(f.addr + 1);
                    assert(disp >= -128 && disp <= 127);
                    rom_[f.addr] = disp & 0xFF;
                    break;
                }
                case Fixup::ABS16: {
                    rom_[f.addr]     = target & 0xFF;
                    rom_[f.addr + 1] = target >> 8;
                    break;
                }
            }
        }
        fixups_.clear();
    }

private:
    void emit_jr(uint8_t opcode, const std::string &lbl) {
        b(opcode);
        uint32_t disp_addr = pc_;
        auto it = labels_.find(lbl);
        if (it != labels_.end()) {
            int32_t disp = (int32_t)it->second - (int32_t)(disp_addr + 1);
            assert(disp >= -128 && disp <= 127);
            b(disp & 0xFF);
        } else {
            fixups_.push_back({disp_addr, lbl, Fixup::REL8});
            b(0);
        }
    }
};

#endif // PATCH_ASM_H
