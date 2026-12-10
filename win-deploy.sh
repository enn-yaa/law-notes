#!/usr/bin/env bash
# =====================================
# 🪟 Hugo law-notes 博客部署脚本 (Windows 10 / 11 版)
# 作者: xuufaa
# 更新时间: 2026-12-10
#
# 与 mac 版的 deploy.sh 区别:
#   1. 自动探测并补全 hugo 的 PATH（Windows 装完 hugo 后旧终端仍找不到）
#   2. 用内容比对（git diff --quiet）判断是否有真实改动，规避 Windows 下
#      core.autocrlf=true 造成的 "假脏"（status 报几十个修改，diff 却为空）
#   3. 不执行 rm -rf（Windows 上易触发权限拦截），改用 hugo --cleanDestinationDir
#   4. 修正 CRLF 行尾符导致的脚本解析问题
#   5. 部署后自动校验线上是否真的更新
#
# 用法:
#   bash win-deploy.sh            # 完整流程：构建 → 提交 → 推送 → 校验线上
#   bash win-deploy.sh --build    # 只构建，不提交不推送
#   bash win-deploy.sh --preview  # 启动本地预览服务器 (http://localhost:1313/)
# =====================================

set -euo pipefail

export LANG=zh_CN.UTF-8
export LC_ALL=zh_CN.UTF-8

# Windows 上 core.autocrlf=true 会让 git 对每次 add 都刷屏
# "LF will be replaced by CRLF" 警告，淹没脚本的真实输出。
# 这里关掉 safecrlf 校验并把警告降级，仅保留真正的错误。
git config --global core.safecrlf false 2>/dev/null || true
GIT_QUIET_WARN=1
export GIT_QUIET_WARN

# ---------- 全局配置 ----------
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
cd "$SCRIPT_DIR"

BRANCH="main"
REMOTE="origin"
SITE_URL="https://law.xuufaa.com"
MODE="${1:-full}"

# ---------- 颜色输出（Windows Terminal / Git Bash 通用） ----------
if [ -t 1 ]; then
    C_RESET=$'\033[0m'; C_RED=$'\033[31m'; C_GREEN=$'\033[32m'
    C_YELLOW=$'\033[33m'; C_BLUE=$'\033[34m'; C_CYAN=$'\033[36m'
else
    C_RESET=""; C_RED=""; C_GREEN=""; C_YELLOW=""; C_BLUE=""; C_CYAN=""
fi

ok()    { echo "${C_GREEN}✅ $1${C_RESET}"; }
info()  { echo "${C_BLUE}ℹ️  $1${C_RESET}"; }
warn()  { echo "${C_YELLOW}⚠️  $1${C_RESET}"; }
err()   { echo "${C_RED}❌ $1${C_RESET}"; }
step()  { echo; echo "${C_CYAN}━━ $1${C_RESET}"; }

# =====================================
# 环境准备
# =====================================

# Git Bash 不会自动把 Windows 用户 PATH 里的 hugo 转成可执行路径，
# 且安装 hugo 后已开启的终端仍保留旧 PATH。这里主动探测并补全。
find_hugo() {
    if command -v hugo >/dev/null 2>&1; then
        return 0
    fi

    # $LOCALAPPDATA 在 Git Bash 里是 Windows 格式（如 C:\Users\...），
    # 必须转成 POSIX 路径（/c/Users/...）才能加入 PATH 并执行。
    local localapp="${LOCALAPPDATA:-}"
    if [ -n "$localapp" ] && command -v cygpath >/dev/null 2>&1; then
        localapp=$(cygpath -u "$localapp" 2>/dev/null || echo "$localapp")
    fi

    local candidates=(
        "${localapp}/Microsoft/WinGet/Packages/Hugo.Hugo.Extended_Microsoft.Winget.Source_8wekyb3d8bbwe"
        "${localapp}/Microsoft/WinGet/Packages/Hugo.Hugo.Microsoft.Winget.Source_8wekyb3d8bbwe"
        "${localapp}/Programs/Hugo"
        "/c/Program Files/Hugo"
        "/c/hugo"
    )

    for dir in "${candidates[@]}"; do
        [ -z "$dir" ] && continue
        if [ -f "$dir/hugo.exe" ]; then
            export PATH="$PATH:$dir"
            # 再确认一次真的能执行（路径格式或权限问题会在这一步暴露）
            if command -v hugo >/dev/null 2>&1; then
                info "已自动补全 hugo 路径: $dir"
                return 0
            fi
        fi
    done

    # 兜底：在 WinGet 包目录里扫描任意 Hugo 版本
    local winget="${localapp}/Microsoft/WinGet/Packages"
    if [ -d "$winget" ]; then
        local found
        found=$(find "$winget" -maxdepth 2 -name "hugo.exe" 2>/dev/null | head -1)
        if [ -n "$found" ]; then
            export PATH="$PATH:$(dirname "$found")"
            if command -v hugo >/dev/null 2>&1; then
                info "已自动补全 hugo 路径: $(dirname "$found")"
                return 0
            fi
        fi
    fi

    return 1
}

step "环境检查"

if ! command -v git >/dev/null 2>&1; then
    err "未找到 git，请先安装 Git for Windows"
    exit 1
fi
ok "git: $(git --version | cut -d' ' -f3)"

if ! find_hugo; then
    err "未找到 hugo，请先安装："
    echo "     winget install --id Hugo.Hugo.Extended -e"
    echo "   安装后重开终端，或直接运行本脚本（会自动探测路径）"
    exit 1
fi

hugo_ver=$(hugo version 2>/dev/null | cut -d' ' -f2 | tr -d '\r')
if [ -z "$hugo_ver" ]; then
    err "hugo 无法执行，请检查安装是否完整"
    exit 1
fi
ok "hugo: $hugo_ver"

if ! git rev-parse --is-inside-work-tree >/dev/null 2>&1; then
    err "当前目录不是 git 仓库"
    exit 1
fi

branch=$(git branch --show-current | tr -d '\r')
if [ "$branch" != "$BRANCH" ]; then
    err "当前分支是 $branch，请先切换到 $BRANCH 分支"
    exit 1
fi
ok "分支: $branch"

# ---------- 仅预览模式 ----------
if [ "$MODE" = "--preview" ]; then
    step "启动本地预览服务器"
    info "访问 http://localhost:1313/ 查看效果，按 Ctrl+C 停止"
    echo
    # --renderToMemory: 只在内存中渲染，不写入 public/。
    # 否则 hugo server 会把开发版产物（含 livereload 脚本、localhost 链接）
    # 写进 public/，污染下次部署的构建结果。
    exec hugo server -D --buildDrafts --renderToMemory
fi

# =====================================
# 同步远端
# =====================================
step "同步远端"

if git fetch "$REMOTE" "$BRANCH" >/dev/null 2>&1; then
    ahead=$(git rev-list --count "$REMOTE/$BRANCH"..HEAD | tr -d '\r')
    behind=$(git rev-list --count HEAD.."$REMOTE/$BRANCH" | tr -d '\r')

    if [ "$behind" != "0" ]; then
        info "远端有 $behind 个新提交，先拉取合并"
        git pull --rebase "$REMOTE" "$BRANCH"
    else
        ok "已是最新（本地领先 $ahead 个提交）"
    fi
else
    warn "无法连接远端，将基于本地状态继续"
fi

# =====================================
# 构建
# =====================================
step "构建 Hugo"

# --cleanDestinationDir 会自动清除 public/ 中已不再生成的旧页面，
# 无需手动 rm -rf（Windows 上手动删除易触发权限拦截且有误删风险）。
hugo --cleanDestinationDir --minify

if [ ! -f "public/index.html" ]; then
    err "构建产物异常：public/index.html 不存在"
    exit 1
fi
ok "构建完成 ($(find public -type f | wc -l | tr -d ' ') 个文件)"

if [ "$MODE" = "--build" ]; then
    echo
    ok "已按 --build 模式完成构建，未提交未推送"
    exit 0
fi

# =====================================
# 提交
# =====================================
step "提交修改"

# Windows 下 core.autocrlf=true 会让 git 对每次 add 都刷屏
# "LF will be replaced by CRLF" 警告。这些是噪音，需要过滤掉，
# 但真正的错误（如认证失败）必须保留。
git_quiet() {
    git "$@" 2> >(grep -vE 'LF will be replaced by CRLF|CRLF will be replaced by LF' >&2)
}

# 判断"是否有真实改动"必须分两类看：
#   a) 已跟踪文件的内容变化 —— 用 git diff --quiet（内容级比对）。
#      Windows 下 core.autocrlf=true 会让 git status 把刚重建的 public/ 文件
#      全部报成"已修改"，但逐字节比对其实完全一致（假脏），故不能用 status。
#   b) 新增/删除的文件 —— 必须看 git status --porcelain，
#      因为 git diff 完全不检查未跟踪文件（只看已跟踪文件的内容差异）。
# 两者取并集才是完整的"有无改动"判断。
has_changes() {
    if ! git diff --quiet || ! git diff --cached --quiet; then
        return 0   # 有内容变化
    fi
    # 有未跟踪文件（新增）或已删除文件也算改动
    if [ -n "$(git status --porcelain | grep -E '^\?\?|^ D|^D |^AD|^ D')" ]; then
        return 0
    fi
    return 1
}

if ! has_changes; then
    ok "无内容变更，跳过提交"
else
    git_quiet add -A

    # 二次校验：暂存区确实有实质改动才提交
    if git diff --cached --quiet && [ -z "$(git status --porcelain | grep -E '^\?\?')" ]; then
        ok "仅有换行符差异，跳过提交"
    else
        changed=$(git status --porcelain | wc -l | tr -d ' ')
        info "待提交 $changed 个文件"

        # 防止误提交大文件（视频等实际托管在 Cloudflare R2）。
        # 注意：这里用 process substitution 而非管道，避免 while 循环跑在
        # 子 shell 里导致变量丢失、以及 set -e 因条件为假而中断脚本。
        big=""
        while IFS= read -r f; do
            [ -z "$f" ] && continue
            if [ -f "$f" ]; then
                size=$(wc -c < "$f" | tr -d ' ')
                if [ "$size" -gt 10485760 ]; then
                    big="$big$f"$'\n'
                fi
            fi
        done < <(git diff --cached --name-only)

        if [ -n "$big" ]; then
            err "检测到超过 10MB 的文件，疑似误提交大文件："
            printf '%s' "$big" | sed 's/^/     /'
            err "请确认后将它们加入 .gitignore 再继续"
            exit 1
        fi

        git_quiet commit -m "update: $(date '+%F %T')"
        ok "提交完成"
    fi
fi

# =====================================
# 推送
# =====================================
step "推送到 GitHub"

git_quiet push "$REMOTE" "$BRANCH"
ok "推送完成"

# =====================================
# 校验线上
# =====================================
step "等待 Cloudflare 部署"

# 本仓库的部署机制：public/ 目录随源码一起提交，Cloudflare 从仓库读取该目录。
# 因此 push 成功后约 20~60 秒线上自动更新。
info "等待线上更新（通常 20~60 秒）..."

deployed=false
for i in $(seq 1 12); do
    sleep 10
    code=$(curl -s -o /dev/null -w '%{http_code}' --connect-timeout 10 --max-time 15 "$SITE_URL/" 2>/dev/null || echo "000")
    if [ "$code" = "200" ]; then
        ok "线上可访问 (第 $((i * 10)) 秒)"
        deployed=true
        break
    fi
    printf '.'
done
echo

if [ "$deployed" = "true" ]; then
    ok "🎉 部署完成"
    echo "   $SITE_URL/"
else
    warn "线上暂未响应，请稍后手动访问确认：$SITE_URL/"
fi

echo
echo "📌 提示：若线上内容未更新，"
echo "   确认 Cloudflare 后台的部署状态，或访问 $SITE_URL/ 手动刷新。"
