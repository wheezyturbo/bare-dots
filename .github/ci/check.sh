#!/bin/sh
# Finds mistakes before they reach the desktop.
#
#   check.sh files     scripts parse, are executable, and exist where they are used
#   check.sh configs   rofi, tmux, kitty and neovim accept their config
#   check.sh build     everything compiles
#   check.sh desktop   starts the session on a fake screen and uses it (CI only)
#
# The first three only read your files, so they are fine on the laptop too:
#   sh ~/.github/ci/check.sh build
# They work in new folders in /tmp and never delete anything.
set -u

ROOT=$(cd "$(dirname "$0")/../.." && pwd)
OUT=/tmp/desktop
PROGRAMS="dwm dwmblocks st slock dwm-panel"
failed=0
cd "$ROOT" || exit 1

ok() { echo "  ok    $*"; }
bad() {
    failed=$((failed + 1))
    echo "  FAIL  $*"
    # shown on the pull request itself
    [ -z "${GITHUB_ACTIONS-}" ] || echo "::error::$*"
}
skip() { echo "  skip  $*"; }
have() { command -v "$1" >/dev/null 2>&1; }

# Tracked files. On the laptop the repository is the bare one in ~/.cfg
tracked() {
    if [ -e "$ROOT/.git" ]; then
        git -c safe.directory='*' ls-files -- "$@"
    else
        git --git-dir="$HOME/.cfg" --work-tree="$ROOT" ls-files -- "$@"
    fi
}

files() {
    [ -n "$(tracked)" ] || { bad "no tracked files found: is this the dotfiles repository?"; return; }
    have shellcheck || skip "shellcheck is not installed: scripts are only parsed"
    tmp=$(mktemp -d)
    tracked | grep -v '^\.config/cfg_backups/' >"$tmp/list"

    n=0
    while IFS= read -r f; do
        [ -f "$f" ] || continue
        shebang=$(head -c 200 "$f" | tr -d '\000' | head -n 1)
        case "$shebang" in
            '#!'*bash*) shell=bash ;;
            '#!'*/sh* | '#!'*'env sh'*) shell='sh' ;;
            *) continue ;;
        esac
        n=$((n + 1))
        [ -x "$f" ] || bad "$f is not executable (chmod +x)"
        if ! msg=$("$shell" -n "$f" 2>&1); then
            bad "$f does not parse: $msg"
        elif have shellcheck && ! msg=$(shellcheck -S error -s "$shell" "$f"); then
            echo "$msg"
            bad "$f: shellcheck found an error"
        fi
    done <"$tmp/list"
    ok "$n scripts looked at"

    # A key or a bar block that points to a script that isn't there does nothing
    : >"$tmp/refs"
    for c in .config/dwm/config.h .config/dwmblocks/blocks.h; do
        [ -f "$c" ] || { bad "$c is missing"; continue; }
        # \" inside C strings, then every path below ~/.config
        sed 's/\\"//g' "$c" |
            grep -oE '(/home/rubyciide|\$HOME|~)/\.config/[A-Za-z0-9_./-]+' |
            sed "s|.*/\.config/|$c .config/|" | sort -u >>"$tmp/refs"
    done
    n=0
    while read -r c f; do
        n=$((n + 1))
        if ! grep -qxF -- "$f" "$tmp/list"; then
            bad "$c uses $f, which is not in the repository"
        elif [ ! -x "$f" ]; then
            bad "$c runs $f, which is not executable"
        fi
    done <"$tmp/refs"
    ok "$n scripts used by keys and the bar"

    while IFS= read -r f; do
        [ -f "$f" ] && grep -IlE '^(<<<<<<< |>>>>>>> )' "$f"
    done <"$tmp/list" >"$tmp/merge"
    while IFS= read -r f; do bad "$f has leftover merge markers"; done <"$tmp/merge"
}

configs() {
    tmp=$(mktemp -d)
    if have rofi; then
        # a broken theme makes every menu open with an error, or not at all
        for f in .config/rofi/config.rasi .local/share/rofi/themes/*.rasi .config/rofi/themes/*.rasi; do
            [ -f "$f" ] || continue
            if msg=$(XDG_CONFIG_HOME="$ROOT/.config" XDG_DATA_HOME="$ROOT/.local/share" \
                rofi -rasi-validate "$ROOT/$f" 2>&1); then ok "$f"
            else echo "$msg"; bad "rofi rejects $f"; fi
        done
    else skip "rofi is not installed"; fi

    if have tmux && [ -f .tmux.conf ]; then
        # own server: a tmux that is running is left alone. No plugins are run.
        grep -vE '^[[:space:]]*run(-shell)?[[:space:]]' .tmux.conf >"$tmp/tmux.conf"
        if msg=$(env -u TMUX tmux -L dotfiles-check -f /dev/null new-session -d 2>&1) &&
            msg=$(env -u TMUX tmux -L dotfiles-check source-file "$tmp/tmux.conf" 2>&1); then
            ok .tmux.conf
        else echo "$msg"; bad "tmux rejects .tmux.conf"; fi
        env -u TMUX tmux -L dotfiles-check kill-server 2>/dev/null
    else skip "tmux is not installed"; fi

    if have kitty && [ -f .config/kitty/kitty.conf ]; then
        if msg=$(kitty +runpy '
import sys
from kitty.config import load_config
bad = []
load_config(sys.argv[-1], accumulate_bad_lines=bad)
for b in bad:
    print(b)
sys.exit(bool(bad))' "$ROOT/.config/kitty/kitty.conf" 2>&1); then ok .config/kitty/kitty.conf
        else echo "$msg"; bad "kitty rejects lines in kitty.conf"; fi
    else skip "kitty is not installed"; fi

    if have nvim; then
        # parsed, not run: that would download every plugin
        tracked '.config/nvim/*.lua' '.config/custom-nvim/*.lua' >"$tmp/lua"
        if msg=$(LIST="$tmp/lua" nvim --clean --headless +'lua
            local bad = 0
            for f in io.lines(vim.env.LIST) do
                local _, e = loadfile(f)
                if e then io.stderr:write(e .. "\n"); bad = bad + 1 end
            end
            vim.cmd(bad > 0 and "cquit" or "quit")' 2>&1); then ok "$(wc -l <"$tmp/lua") neovim files"
        else echo "$msg"; bad "neovim config has a syntax error"; fi
    else skip "neovim is not installed"; fi
}

# From a copy of the tracked sources: a file you forgot to add shows up here,
# and an old build can't hide a mistake
build() {
    tmp=$(mktemp -d)
    for p in $PROGRAMS; do
        [ -f ".config/$p/Makefile" ] || continue
        tracked ".config/$p" >"$tmp/list"
        tar -cf - --exclude='*.o' --exclude=".config/$p/$p" -T "$tmp/list" | tar -xf - -C "$tmp"
        d=$tmp/.config/$p
        if make -C "$d" "$p" >"$tmp/$p.log" 2>&1 && [ -x "$d/$p" ]; then
            ok "$p builds ($(grep -c 'warning:' "$tmp/$p.log") warnings)"
            [ -z "${CI-}" ] || install -m755 "$d/$p" /usr/local/bin/
        else
            cat "$tmp/$p.log"
            bad "$p does not build"
        fi
    done
}

# As the real user with the real paths: config.h has /home/rubyciide in it
desktop() {
    if [ -z "${CI-}" ] || [ "$(id -u)" -ne 0 ]; then
        echo "only for CI: it makes a user and a whole session" >&2
        exit 2
    fi
    H=/home/rubyciide
    id rubyciide >/dev/null 2>&1 || useradd -M -d "$H" rubyciide
    mkdir -p "$H" "$OUT" /tmp/rt
    cp -r .config .local "$H/"
    chown -R rubyciide: "$H" "$OUT" /tmp/rt
    chmod 700 /tmp/rt
    timeout 180 setpriv --reuid=rubyciide --regid=rubyciide --clear-groups \
        env HOME="$H" USER=rubyciide LOGNAME=rubyciide XDG_RUNTIME_DIR=/tmp/rt DISPLAY=:99 \
        LANG=C.UTF-8 LC_ALL=C.UTF-8 SHELL=/bin/sh sh "$ROOT/.github/ci/check.sh" session ||
        failed=$((failed + 1))
}

one() { [ "$(pgrep -xc "$1")" -eq 1 ]; }
no_dwm() { ! pgrep -x dwm >/dev/null; }
windows() { xprop -root _NET_CLIENT_LIST 2>/dev/null | grep -o '0x[0-9a-f]*' | wc -l; }
has_windows() { [ "$(windows)" -eq "$1" ]; }
bar_text() { xprop -root WM_NAME 2>/dev/null | grep '=' | grep -v '"dwm-'; }

# expect "what" command...: true within 10 seconds
expect() {
    what=$1; shift
    i=0
    while [ $i -lt 50 ]; do
        if "$@" >/dev/null 2>&1; then ok "$what"; return 0; fi
        sleep 0.2
        i=$((i + 1))
    done
    bad "$what"
    return 1
}
shot() { import -window root "$OUT/$1.png" 2>/dev/null; }

session() {
    cd "$HOME" || exit 1
    Xvfb :99 -screen 0 1920x1080x24 >"$OUT/xvfb.log" 2>&1 &
    X=$!
    expect "fake screen" xset q || exit 1
    dbus-run-session -- sh "$HOME/.config/dwm/scripts/run.sh" >"$OUT/session.log" 2>&1 &

    expect "dwm starts" one dwm
    expect "status bar starts" one dwmblocks
    expect "status bar has text" bar_text
    sleep 1
    shot 1-start

    xdotool key super+Return
    expect "Super+Return opens a terminal" has_windows 1
    xdotool key super+Return
    expect "a second one" has_windows 2
    shot 2-terminals

    # layouts, tags, focus and size: a crash here would take the session down
    before=$(pgrep -x dwm)
    for k in f m t space space j k h l i d Tab shift+Return shift+space shift+space shift+b shift+b \
        2 ctrl+1 0 1 shift+2 2 shift+1 1 comma period; do
        xdotool key "super+$k"
        sleep 0.05
    done
    sleep 1
    if [ -n "$before" ] && [ "$(pgrep -x dwm)" = "$before" ]; then ok "dwm survives layout, tag and focus keys"
    else bad "dwm crashed on a layout, tag or focus key"; fi

    if have dwm-panel; then
        expect "control panel runs" one dwm-panel
        xdotool key super+x
        expect "Super+x opens it" xdotool search --onlyvisible --name '^Control panel$'
        sleep 0.5
        shot 3-panel
        xdotool key super+x
        sleep 0.5
    fi

    n=$(windows)
    old=$(pgrep -x dwm)
    xdotool key super+shift+q
    sleep 2
    if one dwm && [ "$(pgrep -x dwm)" != "$old" ]; then ok "Super+Shift+q restarts dwm"
    else bad "Super+Shift+q did not restart dwm"; fi
    expect "windows survive the restart" has_windows "$n"
    shot 4-restarted

    touch "/tmp/dwm-logout-$USER"
    pkill -x dwm
    expect "logging out ends dwm" no_dwm
    sleep 1
    no_dwm || bad "dwm came back after logging out"

    if [ "$failed" -ne 0 ]; then
        echo "--- session.log"; tail -n 40 "$OUT/session.log"
        echo "--- dwm.log"; tail -n 20 /tmp/dwm.log
    fi
    kill "$X"
}

case "${1-}" in
    files | configs | build | desktop | session) echo "$1:"; "$1" ;;
    *) sed -n '2,12s/^# \{0,1\}//p' "$0"; exit 2 ;;
esac
[ "$failed" -eq 0 ] || { echo "$failed problem(s)"; exit 1; }
