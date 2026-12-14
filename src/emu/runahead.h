// license:BSD-3-Clause
// shmupmame
#ifndef MAME_EMU_RUNAHEAD_H
#define MAME_EMU_RUNAHEAD_H

#pragma once

class running_machine;

// shmupmame
namespace shmup_bypass {

extern bool g_available;
extern bool g_on;
inline void set_available(bool available) { g_available = available; }
inline bool available() { return g_available; }
// true when the driver should use its bypass
inline bool on() { return g_on; }

} // namespace shmup_bypass

namespace shmup_runahead {

// save states usable for run-ahead: officially supported, or only the game itself isn't marked
// (MACHINE_SUPPORTS_SAVE missing) and no device refuses saving; same as MAME's rewind allows
bool state_ok(running_machine &machine);

enum class phase { OFF, IDLE, SAVE_PENDING, SPECULATING, LOAD_PENDING };

extern phase g_phase;
extern bool g_restoring;
extern int g_frames; // wanted setting (0 = off, 1 to 4 frames), tilde menu slider, saved per game in cfg/<game>.cfg
extern int g_spec_count; // speculative frames emulated in the current cycle
extern int g_cycle_frames; // speculative frames in the current cycle

extern int g_max_frames; // per driver (set at machine start): PSX/ST-V 0, pgm/seibuspi 1, cave 68000 2, batrider/bbakraid 4, others 3
extern int g_max_frames_bypass; // shmupmame
// slider range and saved setting
inline int max_frames() { return g_max_frames; }
inline int wanted_frames() { return g_frames; }
// frames actually used: the setting, capped while the sprite buffer bypass is on (where it reads inputs early)
inline int active_max() { return (g_max_frames_bypass >= 0 && shmup_bypass::available() && shmup_bypass::on() && g_max_frames_bypass < g_max_frames) ? g_max_frames_bypass : g_max_frames; }
inline int frames() { return (g_frames < active_max()) ? g_frames : active_max(); }
inline void set_frames(int frames) { g_frames = (frames < 0) ? 0 : (frames > g_max_frames) ? g_max_frames : frames; }

inline bool active() { return g_phase != phase::OFF; }
inline bool speculating() { return g_phase == phase::SPECULATING; }
inline bool restoring() { return g_restoring; }
inline void real_frame_done() { if (g_phase == phase::IDLE) g_phase = phase::SAVE_PENDING; }
// the last speculative frame of a cycle is the one shown
inline bool last_speculative_frame() { return (g_spec_count + 1) >= g_cycle_frames; }
inline void speculative_frame_done() { if (g_phase == phase::SPECULATING && (++g_spec_count >= g_cycle_frames)) g_phase = phase::LOAD_PENDING; }


} // namespace shmup_runahead

#endif // MAME_EMU_RUNAHEAD_H
