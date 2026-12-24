#!/usr/bin/env python3
# license:BSD-3-Clause
"""Compare a native app with an extracted Windows build via CrossOver."""

import argparse
import os
from pathlib import Path
import subprocess
import tempfile

CX = Path('/Applications/CrossOver.app/Contents/SharedSupport/CrossOver/bin')
FRAMES = 3000
FIRST_ACTION = 1900
PROBE = Path(__file__).with_suffix('.lua').resolve()


def run(command, folder, env=None):
    result = subprocess.run([str(x) for x in command], cwd=folder, env=env,
                            timeout=180, stdout=subprocess.PIPE, stderr=subprocess.STDOUT)
    output = result.stdout.decode(errors='replace')
    if result.returncode or any(msg in output.lower() for msg in ('lua error', 'error running', 'error loading')):
        raise RuntimeError(output[-1800:])
    return output


def capture(args, root, game, mode):
    work = root / game / mode
    work.mkdir(parents=True)
    (work / 'ini').mkdir()
    (work / 'roms').symlink_to(args.roms, target_is_directory=True)
    parameters = f'local TEST_FRAMES, FIRST_ACTION = {FRAMES}, {FIRST_ACTION}\n'
    (work / 'probe.lua').write_text(parameters + PROBE.read_text())
    if mode == 'control':
        (work / 'control').touch()
    env = os.environ.copy()
    if mode == 'windows':
        command = [CX / 'wine', '--bottle', root / 'bottle', '--no-gui', '--wait',
                   '--workdir', work, args.exe]
        plugins = args.exe.parent / 'plugins'
    else:
        contents = args.app / 'Contents'
        command = [contents / 'MacOS/shmupmame-bin']
        resources = contents / 'Resources'
        plugins = resources / 'plugins'
        env.update(SDL_VIDEODRIVER='dummy', SDL_AUDIODRIVER='dummy')
        if mode == 'launcher':
            plugins = str(plugins) + ';' + str(resources / 'launcher-plugins')
            (work / 'ini/macos.ini').write_text(
                'rotate_menus 1\nautofire_extra JOYCODE_1_SLIDER2_NEG_SWITCH\n')
            (work / 'cfg').mkdir()
            (work / 'cfg' / (game + '.cfg')).write_text(
                f'<mameconfig version="10"><system name="{game}"><video>'
                '<target index="0" rotate="270"/></video></system></mameconfig>')
    output = run(command + [game, '-noreadconfig', '-homepath', '.', '-inipath', 'ini',
                           '-rompath', 'roms', '-video', 'none', '-sound', 'none', '-window',
                           '-nojoystick', '-keyboardprovider', 'none', '-skip_gameinfo',
                           '-nothrottle', '-seconds_to_run', '60', '-plugins', '-plugin', 'autofire',
                           '-pluginspath', plugins, '-autoboot_script', 'probe.lua',
                           '-autoboot_delay', '0', '-verbose'], work, env)
    if 'Starting plugin autofire...' not in output or (
            ('Starting plugin shmupsettings...' in output) != (mode == 'launcher')):
        raise RuntimeError(output[:1000])
    if not (work / 'trace.txt').exists():
        raise RuntimeError(output[-1800:])
    trace = (work / 'trace.txt').read_text().splitlines()
    if len(trace) != FRAMES + 1:
        raise RuntimeError(f'{game} {mode}: incomplete trace\n{output[-1200:]}')
    states = {'CPU': [], 'RAM': [], 'video': []}
    for row in trace[1:]:
        cpu, ram, video = row.rsplit(' ', 2)
        states['CPU'].append(cpu)
        states['RAM'].append(ram)
        states['video'].append(video)
    if any(len(set(values)) < 2 for values in states.values()):
        raise RuntimeError(f'{game} {mode}: static trace')
    return trace[0], states


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    for name in ('app', 'exe', 'roms'):
        parser.add_argument(name, type=lambda s: Path(s).resolve(strict=True))
    parser.add_argument('games', nargs='*', default=['batsugunsp', 'ddonpach', 'progearj'])
    args = parser.parse_args()
    failed = False
    with tempfile.TemporaryDirectory(prefix='shmup-compare-') as tmp:
        root = Path(tmp).resolve()
        run([CX / 'cxbottle', '--bottle', root / 'bottle', '--create', '--template', 'win10_64'], root)
        for game in args.games:
            if not game.isalnum():
                parser.error('Expected ROM short names')
            header, ref = capture(args, root, game, 'windows')
            _, _, address, size, *regs = header.split()
            print(f'{game}: Windows, {len(regs)} registers, {size} bytes at {int(address):#x}, '
                  f'{len(set(ref["video"]))} distinct frames', flush=True)
            for mode in ('native', 'launcher', 'control'):
                actual_header, actual = capture(args, root, game, mode)
                if actual_header != header:
                    raise RuntimeError(f'{game}: different screen, RAM or register layout')
                for key, frames in ref.items():
                    diff = [i for i, (a, b) in enumerate(zip(frames, actual[key]), 1) if a != b]
                    print(f'  {mode} {key}: {len(diff)}/{FRAMES} differences'
                          + (f', first at frame {diff[0]}' if diff else ''), flush=True)
                    if mode == 'control':
                        failed |= not diff or diff[0] < FIRST_ACTION
                    else:
                        failed |= bool(diff)
    if failed:
        raise SystemExit('Mismatch or insensitive start-only control')


if __name__ == '__main__':
    main()
