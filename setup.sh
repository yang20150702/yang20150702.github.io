#!/usr/bin/env bash
set -euo pipefail

# ============================================================
#  Yang Blog - One-Click Setup Script (Linux)
#  Installs all base toolchain: Ruby, Bundler, Jekyll
#  Supports: Ubuntu/Debian, CentOS/RHEL/Fedora
# ============================================================

RED='\033[0;31m'; GREEN='\033[0;32m'; YELLOW='\033[1;33m'; NC='\033[0m'
log()  { echo -e "${GREEN}[OK]${NC} $*"; }
warn() { echo -e "${YELLOW}[~]${NC} $*"; }
err()  { echo -e "${RED}[!!]${NC} $*"; exit 1; }

RUBY_VERSION="3.3.6"
NODE_VERSION="20"

detect_os() {
    if [ -f /etc/os-release ]; then
        . /etc/os-release
        OS=$ID
        OS_VERSION=$VERSION_ID
    elif [ -f /etc/redhat-release ]; then
        OS="rhel"
    else
        err "Cannot detect OS. Supported: Ubuntu/Debian/CentOS/Fedora"
    fi
    log "Detected OS: $OS"
}

install_ruby_deps() {
    log "Installing Ruby build dependencies..."
    case $OS in
        ubuntu|debian)
            sudo apt-get update -qq
            sudo apt-get install -y -qq \
                git curl build-essential libssl-dev libreadline-dev \
                zlib1g-dev autoconf bison libyaml-dev libffi-dev \
                libgdbm-dev libncurses5-dev > /dev/null 2>&1
            ;;
        centos|rhel|fedora)
            if command -v dnf &>/dev/null; then
                sudo dnf install -y -q \
                    git curl gcc make openssl-devel readline-devel \
                    zlib-devel autoconf bison libyaml-devel libffi-devel \
                    gdbm-devel ncurses-devel > /dev/null 2>&1
            else
                sudo yum install -y -q \
                    git curl gcc make openssl-devel readline-devel \
                    zlib-devel autoconf bison libyaml-devel libffi-devel \
                    gdbm-devel ncurses-devel > /dev/null 2>&1
            fi
            ;;
    esac
    log "System dependencies installed"
}

install_ruby() {
    if command -v ruby &>/dev/null; then
        CURRENT=$(ruby -e 'puts RUBY_VERSION')
        if [ "$(printf '%s\n' "2.5" "$CURRENT" | sort -V | head -n1)" = "2.5" ]; then
            log "Ruby $CURRENT already installed (>= 2.5, OK)"
            return
        fi
        warn "Ruby $CURRENT is too old, upgrading..."
    fi

    if command -v rbenv &>/dev/null || [ -x "$HOME/.rbenv/bin/rbenv" ]; then
        # rbenv exists but may not be in PATH (first install, shell not reloaded)
        export PATH="$HOME/.rbenv/bin:$PATH"
        eval "$(rbenv init -)" 2>/dev/null || true
        log "rbenv already installed"
    else
        log "Installing rbenv + ruby-build..."
        git clone https://github.com/rbenv/rbenv.git ~/.rbenv --quiet 2>/dev/null || {
            warn "rbenv dir exists but command not found; updating..."
            git -C ~/.rbenv pull --quiet
        }
        git clone https://github.com/rbenv/ruby-build.git \
            ~/.rbenv/plugins/ruby-build --quiet 2>/dev/null || {
            git -C ~/.rbenv/plugins/ruby-build pull --quiet
        }

        export PATH="$HOME/.rbenv/bin:$PATH"
        eval "$(rbenv init -)"

        # Add to shell config if not already there
        for rc in ~/.bashrc ~/.zshrc; do
            if [ -f "$rc" ] && ! grep -q 'rbenv init' "$rc" 2>/dev/null; then
                echo 'export PATH="$HOME/.rbenv/bin:$PATH"' >> "$rc"
                echo 'eval "$(rbenv init -)"' >> "$rc"
            fi
        done
        log "rbenv installed"
    fi

    if rbenv versions --bare 2>/dev/null | grep -q "^${RUBY_VERSION}$"; then
        log "Ruby $RUBY_VERSION already installed via rbenv"
    else
        log "Installing Ruby $RUBY_VERSION (this takes ~2-5 minutes)..."
        rbenv install $RUBY_VERSION -s
        log "Ruby $RUBY_VERSION installed"
    fi
    rbenv local $RUBY_VERSION
    log "Ruby $RUBY_VERSION activated"
}

install_bundler_gems() {
    log "Installing bundler..."
    gem install bundler -q --no-document 2>/dev/null || gem install bundler --no-document
    log "Installing project gems (bundle install)..."
    bundle install --quiet || bundle install
    log "Gems installed"
}

install_nodejs() {
    if command -v node &>/dev/null; then
        CURRENT_NODE=$(node -v | sed 's/v//')
        log "Node.js $CURRENT_NODE already installed"
        return
    fi

    warn "Node.js not found. Installing via nvm..."
    if [ -d "$HOME/.nvm" ]; then
        export NVM_DIR="$HOME/.nvm"
        [ -s "$NVM_DIR/nvm.sh" ] && . "$NVM_DIR/nvm.sh"
    else
        curl -o- https://raw.githubusercontent.com/nvm-sh/nvm/v0.39.7/install.sh | bash
        export NVM_DIR="$HOME/.nvm"
        [ -s "$NVM_DIR/nvm.sh" ] && . "$NVM_DIR/nvm.sh"
    fi
    nvm install $NODE_VERSION
    log "Node.js $(node -v) installed"
}

print_summary() {
    echo ""
    echo "=============================================="
    echo "  Yang Blog - Setup Complete"
    echo "=============================================="
    echo ""
    echo "  Ruby:      $(ruby -v 2>/dev/null || echo 'not found')"
    echo "  Bundler:   $(bundler -v 2>/dev/null || echo 'not found')"
    echo "  Jekyll:    $(bundle exec jekyll -v 2>/dev/null || echo 'not found')"
    echo "  Node.js:   $(node -v 2>/dev/null || echo 'not found')"
    echo ""
    echo "  Start dev server:"
    echo "    bundle exec jekyll serve"
    echo ""
    echo "  Build for production:"
    echo "    bundle exec jekyll build"
    echo ""
    echo "  New post scaffold:"
    echo "    rake post title='My Title'"
    echo "=============================================="
}

main() {
    echo "=============================================="
    echo "  Yang Blog - One-Click Setup"
    echo "=============================================="
    echo ""
    detect_os
    install_ruby_deps
    install_ruby
    install_bundler_gems
    install_nodejs
    print_summary
}

main "$@"
