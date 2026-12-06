test:
    nvim --headless -u tests/minimal_init.lua -c "PlenaryBustedDirectory tests/ {minimal_init = 'tests/minimal_init.lua'}"

test-file file:
    nvim --headless -u tests/minimal_init.lua -c "PlenaryBustedFile {{file}}"

spec:
    allium check specs/

spec-analyse:
    allium analyse specs/

spec-plan:
    allium plan specs/hunknotes-compose.allium

live:
    DIFFBANDIT_DIR="${DIFFBANDIT_DIR:-$HOME/ws/diffbandit.nvim}" nvim --headless -u NONE -i NONE -l tests/live_workflow.lua

live-browser:
    DIFFBANDIT_DIR="${DIFFBANDIT_DIR:-$HOME/ws/diffbandit.nvim}" nvim --headless -u NONE -i NONE -l tests/live_browser.lua

live-compose:
    DIFFBANDIT_DIR="${DIFFBANDIT_DIR:-$HOME/ws/diffbandit.nvim}" nvim --headless -u NONE -i NONE -l tests/live_compose_preview.lua

restart:
    nvim --headless -u NONE -i NONE -l tests/restart_workflow.lua

revisions:
    DIFFBANDIT_DIR="${DIFFBANDIT_DIR:-$HOME/ws/diffbandit.nvim}" nvim --headless -u NONE -i NONE -l tests/live_revisions.lua
