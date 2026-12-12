//! 手写的 shell 补全片段。
//! 子命令项由 main.zig 的 COMMANDS 生成，这里只维护选项区段。

pub const bash_completion_head =
    \\#!/usr/bin/env bash
    \\_zlstack_cli_completion() {
    \\    local cur prev opts
    \\    cur="${COMP_WORDS[COMP_CWORD]}"
    \\    prev="${COMP_WORDS[COMP_CWORD-1]}"
    \\    opts="
;

pub const bash_completion_tail =
    \\"
    \\    if [[ ${COMP_CWORD} -eq 1 ]]; then
    \\        COMPREPLY=( $(compgen -W "${opts}" -- ${cur}) )
    \\        return 0
    \\    fi
    \\    case "${prev}" in
    \\        -s|--sock|--latency-file|--output|--timeout)
    \\            COMPREPLY=( $(compgen -f -- ${cur}) )
    \\            return 0
    \\            ;;
    \\        mirror)
    \\            COMPREPLY=( $(compgen -W "on off status" -- ${cur}) )
    \\            return 0
    \\            ;;
    \\        completion)
    \\            COMPREPLY=( $(compgen -W "bash zsh fish" -- ${cur}) )
    \\            return 0
    \\            ;;
    \\    esac
    \\    if [[ ${cur} == -* ]]; then
    \\        COMPREPLY=( $(compgen -W "-s --sock -j --json --pretty --no-color --color --ascii --watch --watch-diff --count --timeout --output --force -f --raw --pager --no-pager --latency-file --limit --state --sort -h --help -v --version" -- ${cur}) )
    \\        return 0
    \\    fi
    \\}
    \\complete -F _zlstack_cli_completion zlstack-cli
    \\
;

/// P3#17: Zsh completion 头部（subcommands 数组内容由 COMMANDS 生成）
pub const zsh_completion_head =
    \\#compdef zlstack-cli
    \\_zlstack-cli() {
    \\    local -a subcommands
    \\    subcommands=(
;

/// P3#17: Zsh completion 尾部（选项补全是手工维护的：它与 COMMANDS 不重叠）
pub const zsh_completion_tail =
    \\    )
    \\    _arguments -C \
    \\        '(-s --sock)'{-s,--sock}'[指定UDS路径]:file:_files' \
    \\        '(-j --json)'{-j,--json}'[JSON结构化输出]' \
    \\        '--pretty[JSON美化缩进]' \
    \\        '--no-color[禁用ANSI颜色码]' \
    \\        '--color[颜色策略 auto|always|never]:mode:(auto always never)' \
    \\        '--ascii[用 ASCII 符号替代状态与绘制符号]' \
    \\        '--watch[持续监控模式]:seconds:'  \
    \\        '--watch-diff[只显示相对上一轮的字段增量]' \
    \\        '--count[最大刷新轮次]:n:' \
    \\        '--timeout[UDS命令超时]:ms:' \
    \\        '--output[输出重定向]:file:_files'  \
    \\        '--force[允许覆盖已存在的非空输出文件]' \
    \\        '--raw[原始模式]' \
    \\        '--pager[文本输出经 $PAGER 分页]' \
    \\        '--no-pager[关闭分页]' \
    \\        '--latency-file[延迟采样文件]:file:_files' \
    \\        '--limit[ss: 只保留前 N 行]:n:' \
    \\        '--state[ss: 按状态过滤]:state:' \
    \\        '--sort[ss: 排序键 recvq|sendq|port|state]:key:'  \
    \\        '(-h --help)'{-h,--help}'[显示帮助信息]'  \
    \\        '(-v --version)'{-v,--version}'[显示工具与 ABI 版本]'  \
    \\        '1: :->subcmd' \
    \\        '*::arg:->args' \
    \\    case $state in
    \\        subcmd)
    \\            _describe 'zlstack-cli subcommand' subcommands
    \\            ;;
    \\    esac
    \\}
    \\_zlstack-cli "$@"
    \\
;

/// Fish completion 头部（全局选项静态维护，子命令由 COMMANDS 生成）
pub const fish_completion_head =
    \\# fish completion for zlstack-cli
    \\complete -c zlstack-cli -e
    \\
    \\# Global options
    \\complete -c zlstack-cli -s s -l sock -d "指定管理 UDS 套接字路径" -r -F
    \\complete -c zlstack-cli -s j -l json -d "以 JSON 结构化格式输出"
    \\complete -c zlstack-cli -l pretty -d "JSON 美化缩进输出"
    \\complete -c zlstack-cli -l no-color -d "禁用 ANSI 颜色码"
    \\complete -c zlstack-cli -l color -d "颜色策略 auto|always|never" -r -f -a "auto always never"
    \\complete -c zlstack-cli -l ascii -d "使用 ASCII 字符替代 Unicode 块字符"
    \\complete -c zlstack-cli -l watch -d "持续监控模式，每隔 N 秒刷新" -r
    \\complete -c zlstack-cli -l count -d "配合 --watch，最多刷新 N 轮后退出" -r
    \\complete -c zlstack-cli -l watch-diff -d "只显示相对上一轮的字段增量"
    \\complete -c zlstack-cli -l timeout -d "UDS 命令超时 (毫秒)" -r
    \\complete -c zlstack-cli -l output -d "输出重定向到文件" -r -F
    \\complete -c zlstack-cli -s f -l force -d "允许覆盖已存在的非空输出文件"
    \\complete -c zlstack-cli -l raw -d "原始模式"
    \\complete -c zlstack-cli -l pager -d "文本输出经 $PAGER 分页"
    \\complete -c zlstack-cli -l no-pager -d "显式关闭分页"
    \\complete -c zlstack-cli -l latency-file -d "指定延迟采样文件路径" -r -F
    \\complete -c zlstack-cli -l limit -d "[ss] 只保留排序后前 N 行" -r
    \\complete -c zlstack-cli -l state -d "[ss] 按套接字状态过滤" -r
    \\complete -c zlstack-cli -l sort -d "[ss] 排序键: recvq|sendq|port|state" -r -f -a "recvq sendq port state"
    \\complete -c zlstack-cli -s h -l help -d "显示帮助信息"
    \\complete -c zlstack-cli -s v -l version -d "显示工具与 ABI 版本"
    \\
    \\# Subcommands
    \\
;
