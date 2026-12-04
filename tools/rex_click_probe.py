#!/usr/bin/env python3
"""Display OSC 8 and plain targets and report terminal input without acting on it."""
import os
from pathlib import Path
import sys
import termios
import tty


def link(label, target):
    return f']8;;{target}\{label}]8;;\'


def main():
    fd = sys.stdin.fileno()
    previous = termios.tcgetattr(fd)
    try:
        tty.setraw(fd)
        print('[?1000h[?1002h[?1006h', end='')
        print('Rex click probe: plain click, drag, then try the client link modifier.', end='
')
        print('1. ' + link('OSC 8 file', Path(__file__).resolve().as_uri()), end='
')
        print('2. Plain file span (no OSC 8)', end='
')
        print('3. ' + link('OSC 8 web', 'https://example.com/'), end='
')
        print('Input bytes appear below. Press q to quit.', end='
', flush=True)
        while data := os.read(fd, 256):
            if data == b'q' or b'' in data:
                break
            print(repr(data), end='
', flush=True)
    finally:
        print('[?1006l[?1002l[?1000l', end='', flush=True)
        termios.tcsetattr(fd, termios.TCSADRAIN, previous)


if __name__ == '__main__':
    main()
