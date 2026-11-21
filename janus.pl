#!/usr/bin/env perl
# Janus — opencode config editor: local GUI server & CORS-bypass proxy.
# Run: serves the GUI in your browser (127.0.0.1:4444 + fallbacks), quits when
# the tab closes. Needs libwww-perl (+LWP::Protocol::https for https targets).
# ============================================================================
use strict;
use warnings;
use IO::Socket::INET;
use IO::Select;
use LWP::UserAgent;
use HTTP::Request;
use JSON::PP qw(encode_json decode_json);
use POSIX qw(strftime);
use Time::HiRes qw(time);

$SIG{PIPE} = 'IGNORE';
$| = 1;

# Windows: perl.exe gets a console on double-click; hand off once to wperl.exe
# (same build, no console). JANUS_NO_RELAUNCH=1 keeps the console.
BEGIN {
  if ($^O eq 'MSWin32'
      && !$ENV{JANUS_CHILD}
      && !$ENV{JANUS_NO_RELAUNCH}) {
    my $exe = $^X;
    # perl.exe -> wperl.exe (same directory, same build).
    if ($exe =~ /(^|[\\\/])perl\.exe$/i) {
      (my $w = $exe) =~ s/perl\.exe$/wperl.exe/i;
      if (-f $w) {
        $ENV{JANUS_CHILD} = 1;
        # system(1,...) is P_NOWAIT on Win32: spawn detached, then leave.
        my $rc = eval { system(1, $w, $0, @ARGV) };
        if (defined($rc) && $rc > 0) {
          # Note: eval always returns true via the trailing 1.
          my $alive = 1;
          for (1..10) {
            select(undef, undef, undef, 0.2);
            $alive = kill(0, $rc);
            last if !$alive;
          }
          if ($alive) {
            exit 0;
          }
          warn "[$0] background process exited immediately - continuing here so you can see why.\n";
        }
        delete $ENV{JANUS_CHILD};   # spawn failed (or died right away) - carry on with a console
      }
    }
  }
}

# wperl has no console: log to a file instead.
if ($^O eq 'MSWin32' && $^X =~ /wperl\.exe$/i) {
  my $dir = $ENV{TEMP} || $ENV{TMP} || ".";
  my $logf = $dir . "\\janus-config-editor.log";
  # NOTE: eval always returns true (trailing 1).
  eval { open(STDOUT, ">>", $logf) or open(STDOUT, ">", "NUL") };
  eval { open(STDERR, ">>", $logf) or open(STDERR, ">", "NUL") };
  eval { open(STDIN,  "<",  "NUL"); 1; };
  select((select(STDOUT), $| = 1)[0]);
}

my $APP_NAME = "Janus";
my $APP_VER  = "2.6.4";
my $DEFAULT_HOST = "127.0.0.1";

my %sessions;
my $shutdown_at = 0;
my $prev_session_count = 0;
my $ui_seen = 0;
# TTL 120s: browsers throttle hidden-tab timers; allow several missed beats.
my $HB_TTL_SECONDS = 120;
my $QUIT_GRACE_SEC = 4;
# No-UI watchdog: never hold the port without a tab. JANUS_NO_UI_QUIT (sec).
my $NO_UI_QUIT_SEC = (defined $ENV{JANUS_NO_UI_QUIT} && $ENV{JANUS_NO_UI_QUIT} =~ /^\d+$/ && $ENV{JANUS_NO_UI_QUIT} > 0)
  ? int($ENV{JANUS_NO_UI_QUIT}) : 60;
my $started_at = time();
my %proxy_worker_pids;
my $MAX_PROXY_WORKERS = 16;
# Port we actually bound to; used to validate the Host header on /proxy.
my $LISTEN_PORT = 0;

# Reap known proxy worker PIDs (POSIX only; Strawberry fork/ChLD is flaky).
my $_WNOHANG = eval { POSIX::WNOHANG() } || 1;
if ($^O ne 'MSWin32') {
  $SIG{CHLD} = sub {
    local ($!, $?);
    while ((my $pid = waitpid(-1, $_WNOHANG)) > 0) {
      delete $proxy_worker_pids{$pid};
    }
  };
} else {
  # Win32: DEFAULT, prune the pid table periodically.
  $SIG{CHLD} = 'DEFAULT';
}

sub _now_str { strftime("%Y-%m-%d %H:%M:%S", localtime()) }
sub _log_ln  { print "[" . _now_str() . "] " . join("", @_) . "\n" }

# Release listener, workers, lock: port frees immediately (Win TIME_WAIT safe).
my ($_server_socket, $_lock_fh_cleanup, $_lock_path_cleanup);
sub _cleanup_and_exit {
  my ($code) = @_;
  $code = 0 unless defined($code);
  _log_ln("Shutting down server.");
  # 1. stop accepting; 2. kill workers; 3. release lock.
  if ($_server_socket) {
    eval { shutdown($_server_socket, 2); 1; };  # 2 = SHUT_RDWR
    eval { close($_server_socket); 1; };
    $_server_socket = undef;
  }
  # 2. Terminate any still-running proxy worker children so they don't orphan.
  if ($^O ne 'MSWin32' && %proxy_worker_pids) {
    for my $wpid (keys %proxy_worker_pids) {
      eval { kill('TERM', $wpid); 1; };
    }
    # Give them a brief moment to exit before we exit; on POSIX the children
    # inherit no shared state so leaving them reaped by init is acceptable too.
    select(undef, undef, undef, 0.15);
  }
  # 3. Release the single-instance lock file so a future run does not see
  # a stale lock and bail out early.
  if ($_lock_fh_cleanup) {
    eval {
      truncate($_lock_fh_cleanup, 0);
      close($_lock_fh_cleanup);
      1;
    };
    undef $_lock_fh_cleanup;
  }
  if ($_lock_path_cleanup) {
    eval { unlink($_lock_path_cleanup); 1; };
  }
  exit($code);
}
$SIG{INT}  = sub { _cleanup_and_exit(0); };
$SIG{TERM} = sub { _cleanup_and_exit(0); };
if ($^O eq 'MSWin32') {
  # On Windows, Ctrl-C/close events arrive as SIGBREAK. wperl.exe started by
  # double-click also receives SIGBREAK when its parent console (if any) dies.
  eval { $SIG{BREAK} = sub { _cleanup_and_exit(0); }; 1; };
}

sub _prune_sessions {
  my ($now) = @_;
  $now = time() if !defined($now);
  for my $sid (keys %sessions) {
    delete $sessions{$sid} if ($now - ($sessions{$sid} || 0)) > $HB_TTL_SECONDS;
  }
}

sub _maybe_schedule_shutdown {
  my ($now, $reason) = @_;
  return if $shutdown_at;
  $shutdown_at = $now + $QUIT_GRACE_SEC;
  _log_ln($reason . "; shutting down server in $QUIT_GRACE_SEC seconds...");
}

sub _cancel_shutdown {
  return if !$shutdown_at;
  $shutdown_at = 0;
  _log_ln("shutdown canceled (UI tab active)");
}

my $HTML = <<'HTML_END_OF_FILE';
<!doctype html>
<html lang="en">
<head>
<meta charset="UTF-8" />
<meta name="viewport" content="width=device-width, initial-scale=1.0, viewport-fit=cover" />
<meta name="color-scheme" content="light dark" />
<meta name="theme-color" content="#efeff2" media="(prefers-color-scheme: light)" />
<meta name="theme-color" content="#1c1c1e" media="(prefers-color-scheme: dark)" />
<title>Janus — opencode config editor</title>
<link rel="icon" type="image/svg+xml" href="data:image/svg+xml,%3Csvg xmlns='http://www.w3.org/2000/svg' viewBox='0 0 24 24' fill='none' stroke='%23007aff' stroke-width='2.5' stroke-linecap='round' stroke-linejoin='round'%3E%3Cpath d='M21 2l-2 2m-7.61 7.61a5.5 5.5 0 1 1-7.778 7.778 5.5 5.5 0 0 1 7.777-7.777zm0 0L15.5 7.5m0 0l3 3L22 7l-3-3m-3.5 3.5L19 4'/%3E%3C/svg%3E" />
<script>/**
 * marked v18.0.5 - a markdown parser
 * Copyright (c) 2018-2026, MarkedJS. (MIT License)
 * Copyright (c) 2011-2018, Christopher Jeffrey. (MIT License)
 * https://github.com/markedjs/marked
 */

/**
 * DO NOT EDIT THIS FILE
 * The code in this file is generated from files in ./src/
 */
(function(g,f){if(typeof exports=="object"&&typeof module<"u"){module.exports=f()}else if("function"==typeof define && define.amd){define("marked",f)}else {g["marked"]=f()}}(typeof globalThis < "u" ? globalThis : typeof self < "u" ? self : this,function(){var exports={};var __exports=exports;var module={exports};
"use strict";var N=Object.defineProperty;var Oe=Object.getOwnPropertyDescriptor;var we=Object.getOwnPropertyNames;var ye=Object.prototype.hasOwnProperty;var Pe=(l,e)=>{for(var t in e)N(l,t,{get:e[t],enumerable:!0})},Se=(l,e,t,n)=>{if(e&&typeof e=="object"||typeof e=="function")for(let s of we(e))!ye.call(l,s)&&s!==t&&N(l,s,{get:()=>e[s],enumerable:!(n=Oe(e,s))||n.enumerable});return l};var $e=l=>Se(N({},"__esModule",{value:!0}),l);var Rt={};Pe(Rt,{Hooks:()=>P,Lexer:()=>x,Marked:()=>C,Parser:()=>b,Renderer:()=>y,TextRenderer:()=>S,Tokenizer:()=>w,defaults:()=>T,getDefaults:()=>_,lexer:()=>bt,marked:()=>g,options:()=>ht,parse:()=>mt,parseInline:()=>ft,parser:()=>xt,setOptions:()=>kt,use:()=>dt,walkTokens:()=>gt});module.exports=$e(Rt);function _(){return{async:!1,breaks:!1,extensions:null,gfm:!0,hooks:null,pedantic:!1,renderer:null,silent:!1,tokenizer:null,walkTokens:null}}var T=_();function Q(l){T=l}var z={exec:()=>null};function E(l){let e=[];return t=>{let n=Math.max(0,Math.min(3,t-1)),s=e[n];return s||(s=l(n),e[n]=s),s}}function d(l,e=""){let t=typeof l=="string"?l:l.source,n={replace:(s,r)=>{let i=typeof r=="string"?r:r.source;return i=i.replace(m.caret,"$1"),t=t.replace(s,i),n},getRegex:()=>new RegExp(t,e)};return n}var Le=((l="")=>{try{return!!new RegExp("(?<=1)(?<!1)"+l)}catch{return!1}})(),m={codeRemoveIndent:/^(?: {1,4}| {0,3}\t)/gm,outputLinkReplace:/\\([\[\]])/g,indentCodeCompensation:/^(\s+)(?:```)/,beginningSpace:/^\s+/,endingHash:/#$/,startingSpaceChar:/^ /,endingSpaceChar:/ $/,nonSpaceChar:/[^ ]/,newLineCharGlobal:/\n/g,tabCharGlobal:/\t/g,multipleSpaceGlobal:/\s+/g,blankLine:/^[ \t]*$/,doubleBlankLine:/\n[ \t]*\n[ \t]*$/,blockquoteStart:/^ {0,3}>/,blockquoteSetextReplace:/\n {0,3}((?:=+|-+) *)(?=\n|$)/g,blockquoteSetextReplace2:/^ {0,3}>[ \t]?/gm,listReplaceNesting:/^ {1,4}(?=( {4})*[^ ])/g,listIsTask:/^\[[ xX]\] +\S/,listReplaceTask:/^\[[ xX]\] +/,listTaskCheckbox:/\[[ xX]\]/,anyLine:/\n.*\n/,hrefBrackets:/^<(.*)>$/,tableDelimiter:/[:|]/,tableAlignChars:/^\||\| *$/g,tableRowBlankLine:/\n[ \t]*$/,tableAlignRight:/^ *-+: *$/,tableAlignCenter:/^ *:-+: *$/,tableAlignLeft:/^ *:-+ *$/,startATag:/^<a /i,endATag:/^<\/a>/i,startPreScriptTag:/^<(pre|code|kbd|script)(\s|>)/i,endPreScriptTag:/^<\/(pre|code|kbd|script)(\s|>)/i,startAngleBracket:/^</,endAngleBracket:/>$/,pedanticHrefTitle:/^([^'"]*[^\s])\s+(['"])(.*)\2/,unicodeAlphaNumeric:/[\p{L}\p{N}]/u,escapeTest:/[&<>"']/,escapeReplace:/[&<>"']/g,escapeTestNoEncode:/[<>"']|&(?!(#\d{1,7}|#[Xx][a-fA-F0-9]{1,6}|\w+);)/,escapeReplaceNoEncode:/[<>"']|&(?!(#\d{1,7}|#[Xx][a-fA-F0-9]{1,6}|\w+);)/g,caret:/(^|[^\[])\^/g,percentDecode:/%25/g,findPipe:/\|/g,splitPipe:/ \|/,slashPipe:/\\\|/g,carriageReturn:/\r\n|\r/g,spaceLine:/^ +$/gm,notSpaceStart:/^\S*/,endingNewline:/\n$/,listItemRegex:l=>new RegExp(`^( {0,3}${l})((?:[	 ][^\\n]*)?(?:\\n|$))`),nextBulletRegex:E(l=>new RegExp(`^ {0,${l}}(?:[*+-]|\\d{1,9}[.)])((?:[ 	][^\\n]*)?(?:\\n|$))`)),hrRegex:E(l=>new RegExp(`^ {0,${l}}((?:- *){3,}|(?:_ *){3,}|(?:\\* *){3,})(?:\\n+|$)`)),fencesBeginRegex:E(l=>new RegExp(`^ {0,${l}}(?:\`\`\`|~~~)`)),headingBeginRegex:E(l=>new RegExp(`^ {0,${l}}#`)),htmlBeginRegex:E(l=>new RegExp(`^ {0,${l}}<(?:[a-z].*>|!--)`,"i")),blockquoteBeginRegex:E(l=>new RegExp(`^ {0,${l}}>`))},_e=/^(?:[ \t]*(?:\n|$))+/,ze=/^((?: {4}| {0,3}\t)[^\n]+(?:\n(?:[ \t]*(?:\n|$))*)?)+/,Me=/^ {0,3}(`{3,}(?=[^`\n]*(?:\n|$))|~{3,})([^\n]*)(?:\n|$)(?:|([\s\S]*?)(?:\n|$))(?: {0,3}\1[~`]* *(?=\n|$)|$)/,D=/^ {0,3}((?:-[\t ]*){3,}|(?:_[ \t]*){3,}|(?:\*[ \t]*){3,})(?:\n+|$)/,Ee=/^ {0,3}(#{1,6})(?=\s|$)(.*)(?:\n+|$)/,F=/ {0,3}(?:[*+-]|\d{1,9}[.)])/,ae=/^(?!bull |blockCode|fences|blockquote|heading|html|table)((?:.|\n(?!\s*?\n|bull |blockCode|fences|blockquote|heading|html|table))+?)\n {0,3}(=+|-+) *(?:\n+|$)/,le=d(ae).replace(/bull/g,F).replace(/blockCode/g,/(?: {4}| {0,3}\t)/).replace(/fences/g,/ {0,3}(?:`{3,}|~{3,})/).replace(/blockquote/g,/ {0,3}>/).replace(/heading/g,/ {0,3}#{1,6}/).replace(/html/g,/ {0,3}<[^\n>]+>\n/).replace(/\|table/g,"").getRegex(),Ie=d(ae).replace(/bull/g,F).replace(/blockCode/g,/(?: {4}| {0,3}\t)/).replace(/fences/g,/ {0,3}(?:`{3,}|~{3,})/).replace(/blockquote/g,/ {0,3}>/).replace(/heading/g,/ {0,3}#{1,6}/).replace(/html/g,/ {0,3}<[^\n>]+>\n/).replace(/table/g,/ {0,3}\|?(?:[:\- ]*\|)+[\:\- ]*\n/).getRegex(),U=/^([^\n]+(?:\n(?!hr|heading|lheading|blockquote|fences|list|html|table| +\n)[^\n]+)*)/,Ae=/^[^\n]+/,K=/(?!\s*\])(?:\\[\s\S]|[^\[\]\\])+/,Ce=d(/^ {0,3}\[(label)\]: *(?:\n[ \t]*)?([^<\s][^\s]*|<.*?>)(?:(?: +(?:\n[ \t]*)?| *\n[ \t]*)(title))? *(?:\n+|$)/).replace("label",K).replace("title",/(?:"(?:\\"?|[^"\\])*"|'[^'\n]*(?:\n[^'\n]+)*\n?'|\([^()]*\))/).getRegex(),Be=d(/^(bull)([ \t][^\n]*?)?(?:\n|$)/).replace(/bull/g,F).getRegex(),H="address|article|aside|base|basefont|blockquote|body|caption|center|col|colgroup|dd|details|dialog|dir|div|dl|dt|fieldset|figcaption|figure|footer|form|frame|frameset|h[1-6]|head|header|hr|html|iframe|legend|li|link|main|menu|menuitem|meta|nav|noframes|ol|optgroup|option|p|param|search|section|summary|table|tbody|td|tfoot|th|thead|title|tr|track|ul",W=/<!--(?:-?>|[\s\S]*?(?:-->|$))/,De=d("^ {0,3}(?:<(script|pre|style|textarea)[\\s>][\\s\\S]*?(?:</\\1>[^\\n]*\\n+|$)|comment[^\\n]*(\\n+|$)|<\\?[\\s\\S]*?(?:\\?>\\n*|$)|<![A-Z][\\s\\S]*?(?:>\\n*|$)|<!\\[CDATA\\[[\\s\\S]*?(?:\\]\\]>\\n*|$)|</?(tag)(?: +|\\n|/?>)[\\s\\S]*?(?:(?:\\n[ 	]*)+\\n|$)|<(?!script|pre|style|textarea)([a-z][\\w-]*)(?:attribute)*? */?>(?=[ \\t]*(?:\\n|$))[\\s\\S]*?(?:(?:\\n[ 	]*)+\\n|$)|</(?!script|pre|style|textarea)[a-z][\\w-]*\\s*>(?=[ \\t]*(?:\\n|$))[\\s\\S]*?(?:(?:\\n[ 	]*)+\\n|$))","i").replace("comment",W).replace("tag",H).replace("attribute",/ +[a-zA-Z:_][\w.:-]*(?: *= *"[^"\n]*"| *= *'[^'\n]*'| *= *[^\s"'=<>`]+)?/).getRegex(),ue=d(U).replace("hr",D).replace("heading"," {0,3}#{1,6}(?:\\s|$)").replace("|lheading","").replace("|table","").replace("blockquote"," {0,3}>").replace("fences"," {0,3}(?:`{3,}(?=[^`\\n]*\\n)|~{3,})[^\\n]*\\n").replace("list"," {0,3}(?:[*+-]|1[.)])[ \\t]+[^ \\t\\n]").replace("html","</?(?:tag)(?: +|\\n|/?>)|<(?:script|pre|style|textarea|!--)").replace("tag",H).getRegex(),qe=d(/^( {0,3}> ?(paragraph|[^\n]*)(?:\n|$))+/).replace("paragraph",ue).getRegex(),X={blockquote:qe,code:ze,def:Ce,fences:Me,heading:Ee,hr:D,html:De,lheading:le,list:Be,newline:_e,paragraph:ue,table:z,text:Ae},ie=d("^ *([^\\n ].*)\\n {0,3}((?:\\| *)?:?-+:? *(?:\\| *:?-+:? *)*(?:\\| *)?)(?:\\n((?:(?! *\\n|hr|heading|blockquote|code|fences|list|html).*(?:\\n|$))*)\\n*|$)").replace("hr",D).replace("heading"," {0,3}#{1,6}(?:\\s|$)").replace("blockquote"," {0,3}>").replace("code","(?: {4}| {0,3}	)[^\\n]").replace("fences"," {0,3}(?:`{3,}(?=[^`\\n]*\\n)|~{3,})[^\\n]*\\n").replace("list"," {0,3}(?:[*+-]|1[.)])[ \\t]").replace("html","</?(?:tag)(?: +|\\n|/?>)|<(?:script|pre|style|textarea|!--)").replace("tag",H).getRegex(),ve={...X,lheading:Ie,table:ie,paragraph:d(U).replace("hr",D).replace("heading"," {0,3}#{1,6}(?:\\s|$)").replace("|lheading","").replace("table",ie).replace("blockquote"," {0,3}>").replace("fences"," {0,3}(?:`{3,}(?=[^`\\n]*\\n)|~{3,})[^\\n]*\\n").replace("list"," {0,3}(?:[*+-]|1[.)])[ \\t]+[^ \\t\\n]").replace("html","</?(?:tag)(?: +|\\n|/?>)|<(?:script|pre|style|textarea|!--)").replace("tag",H).getRegex()},He={...X,html:d(`^ *(?:comment *(?:\\n|\\s*$)|<(tag)[\\s\\S]+?</\\1> *(?:\\n{2,}|\\s*$)|<tag(?:"[^"]*"|'[^']*'|\\s[^'"/>\\s]*)*?/?> *(?:\\n{2,}|\\s*$))`).replace("comment",W).replace(/tag/g,"(?!(?:a|em|strong|small|s|cite|q|dfn|abbr|data|time|code|var|samp|kbd|sub|sup|i|b|u|mark|ruby|rt|rp|bdi|bdo|span|br|wbr|ins|del|img)\\b)\\w+(?!:|[^\\w\\s@]*@)\\b").getRegex(),def:/^ *\[([^\]]+)\]: *<?([^\s>]+)>?(?: +(["(][^\n]+[")]))? *(?:\n+|$)/,heading:/^(#{1,6})(.*)(?:\n+|$)/,fences:z,lheading:/^(.+?)\n {0,3}(=+|-+) *(?:\n+|$)/,paragraph:d(U).replace("hr",D).replace("heading",` *#{1,6} *[^
]`).replace("lheading",le).replace("|table","").replace("blockquote"," {0,3}>").replace("|fences","").replace("|list","").replace("|html","").replace("|tag","").getRegex()},Ze=/^\\([!"#$%&'()*+,\-./:;<=>?@\[\]\\^_`{|}~])/,Ge=/^(`+)([^`]|[^`][\s\S]*?[^`])\1(?!`)/,pe=/^( {2,}|\\)\n(?!\s*$)/,Ne=/^(`+|[^`])(?:(?= {2,}\n)|[\s\S]*?(?:(?=[\\<!\[`*_]|\b_|$)|[^ ](?= {2,}\n)))/,I=/[\p{P}\p{S}]/u,Z=/[\s\p{P}\p{S}]/u,J=/[^\s\p{P}\p{S}]/u,Qe=d(/^((?![*_])punctSpace)/,"u").replace(/punctSpace/g,Z).getRegex(),ce=/(?!~)[\p{P}\p{S}]/u,je=/(?!~)[\s\p{P}\p{S}]/u,Fe=/(?:[^\s\p{P}\p{S}]|~)/u,Ue=d(/link|precode-code|html/,"g").replace("link",/\[(?:[^\[\]`]|(?<a>`+)[^`]+\k<a>(?!`))*?\]\((?:\\[\s\S]|[^\\\(\)]|\((?:\\[\s\S]|[^\\\(\)])*\))*\)/).replace("precode-",Le?"(?<!`)()":"(^^|[^`])").replace("code",/(?<b>`+)[^`]+\k<b>(?!`)/).replace("html",/<(?! )[^<>]*?>/).getRegex(),he=/^(?:\*+(?:((?!\*)punct)|([^\s*]))?)|^_+(?:((?!_)punct)|([^\s_]))?/,Ke=d(he,"u").replace(/punct/g,I).getRegex(),We=d(he,"u").replace(/punct/g,ce).getRegex(),ke="^[^_*]*?__[^_*]*?\\*[^_*]*?(?=__)|[^*]+(?=[^*])|(?!\\*)punct(\\*+)(?=[\\s]|$)|notPunctSpace(\\*+)(?!\\*)(?=punctSpace|$)|(?!\\*)punctSpace(\\*+)(?=notPunctSpace)|[\\s](\\*+)(?!\\*)(?=punct)|(?!\\*)punct(\\*+)(?!\\*)(?=punct)|notPunctSpace(\\*+)(?=notPunctSpace)",Xe=d(ke,"gu").replace(/notPunctSpace/g,J).replace(/punctSpace/g,Z).replace(/punct/g,I).getRegex(),Je=d(ke,"gu").replace(/notPunctSpace/g,Fe).replace(/punctSpace/g,je).replace(/punct/g,ce).getRegex(),Ve=d("^[^_*]*?\\*\\*[^_*]*?_[^_*]*?(?=\\*\\*)|[^_]+(?=[^_])|(?!_)punct(_+)(?=[\\s]|$)|notPunctSpace(_+)(?!_)(?=punctSpace|$)|(?!_)punctSpace(_+)(?=notPunctSpace)|[\\s](_+)(?!_)(?=punct)|(?!_)punct(_+)(?!_)(?=punct)","gu").replace(/notPunctSpace/g,J).replace(/punctSpace/g,Z).replace(/punct/g,I).getRegex(),Ye=d(/^~~?(?:((?!~)punct)|[^\s~])/,"u").replace(/punct/g,I).getRegex(),et="^[^~]+(?=[^~])|(?!~)punct(~~?)(?=[\\s]|$)|notPunctSpace(~~?)(?!~)(?=punctSpace|$)|(?!~)punctSpace(~~?)(?=notPunctSpace)|[\\s](~~?)(?!~)(?=punct)|(?!~)punct(~~?)(?!~)(?=punct)|notPunctSpace(~~?)(?=notPunctSpace)",tt=d(et,"gu").replace(/notPunctSpace/g,J).replace(/punctSpace/g,Z).replace(/punct/g,I).getRegex(),nt=d(/\\(punct)/,"gu").replace(/punct/g,I).getRegex(),rt=d(/^<(scheme:[^\s\x00-\x1f<>]*|email)>/).replace("scheme",/[a-zA-Z][a-zA-Z0-9+.-]{1,31}/).replace("email",/[a-zA-Z0-9.!#$%&'*+/=?^_`{|}~-]+(@)[a-zA-Z0-9](?:[a-zA-Z0-9-]{0,61}[a-zA-Z0-9])?(?:\.[a-zA-Z0-9](?:[a-zA-Z0-9-]{0,61}[a-zA-Z0-9])?)+(?![-_])/).getRegex(),st=d(W).replace("(?:-->|$)","-->").getRegex(),it=d("^comment|^</[a-zA-Z][\\w:-]*\\s*>|^<[a-zA-Z][\\w-]*(?:attribute)*?\\s*/?>|^<\\?[\\s\\S]*?\\?>|^<![a-zA-Z]+\\s[\\s\\S]*?>|^<!\\[CDATA\\[[\\s\\S]*?\\]\\]>").replace("comment",st).replace("attribute",/\s+[a-zA-Z:_][\w.:-]*(?:\s*=\s*"[^"]*"|\s*=\s*'[^']*'|\s*=\s*[^\s"'=<>`]+)?/).getRegex(),v=/(?:\[(?:\\[\s\S]|[^\[\]\\])*\]|\\[\s\S]|`+(?!`)[^`]*?`+(?!`)|``+(?=\])|[^\[\]\\`])*?/,ot=d(/^!?\[(label)\]\(\s*(href)(?:(?:[ \t]+(?:\n[ \t]*)?|\n[ \t]*)(title))?\s*\)/).replace("label",v).replace("href",/<(?:\\.|[^\n<>\\])+>|[^ \t\n\x00-\x1f]*/).replace("title",/"(?:\\"?|[^"\\])*"|'(?:\\'?|[^'\\])*'|\((?:\\\)?|[^)\\])*\)/).getRegex(),de=d(/^!?\[(label)\]\[(ref)\]/).replace("label",v).replace("ref",K).getRegex(),ge=d(/^!?\[(ref)\](?:\[\])?/).replace("ref",K).getRegex(),at=d("reflink|nolink(?!\\()","g").replace("reflink",de).replace("nolink",ge).getRegex(),oe=/[hH][tT][tT][pP][sS]?|[fF][tT][pP]/,V={_backpedal:z,anyPunctuation:nt,autolink:rt,blockSkip:Ue,br:pe,code:Ge,del:z,delLDelim:z,delRDelim:z,emStrongLDelim:Ke,emStrongRDelimAst:Xe,emStrongRDelimUnd:Ve,escape:Ze,link:ot,nolink:ge,punctuation:Qe,reflink:de,reflinkSearch:at,tag:it,text:Ne,url:z},lt={...V,link:d(/^!?\[(label)\]\((.*?)\)/).replace("label",v).getRegex(),reflink:d(/^!?\[(label)\]\s*\[([^\]]*)\]/).replace("label",v).getRegex()},j={...V,emStrongRDelimAst:Je,emStrongLDelim:We,delLDelim:Ye,delRDelim:tt,url:d(/^((?:protocol):\/\/|www\.)(?:[a-zA-Z0-9\-]+\.?)+[^\s<]*|^email/).replace("protocol",oe).replace("email",/[A-Za-z0-9._+-]+(@)[a-zA-Z0-9-_]+(?:\.[a-zA-Z0-9-_]*[a-zA-Z0-9])+(?![-_])/).getRegex(),_backpedal:/(?:[^?!.,:;*_'"~()&]+|\([^)]*\)|&(?![a-zA-Z0-9]+;$)|[?!.,:;*_'"~)]+(?!$))+/,del:/^(~~?)(?=[^\s~])((?:\\[\s\S]|[^\\])*?(?:\\[\s\S]|[^\s~\\]))\1(?=[^~]|$)/,text:d(/^([`~]+|[^`~])(?:(?= {2,}\n)|(?=[a-zA-Z0-9.!#$%&'*+\/=?_`{\|}~-]+@)|[\s\S]*?(?:(?=[\\<!\[`*~_]|\b_|protocol:\/\/|www\.|$)|[^ ](?= {2,}\n)|[^a-zA-Z0-9.!#$%&'*+\/=?_`{\|}~-](?=[a-zA-Z0-9.!#$%&'*+\/=?_`{\|}~-]+@)))/).replace("protocol",oe).getRegex()},ut={...j,br:d(pe).replace("{2,}","*").getRegex(),text:d(j.text).replace("\\b_","\\b_| {2,}\\n").replace(/\{2,\}/g,"*").getRegex()},q={normal:X,gfm:ve,pedantic:He},A={normal:V,gfm:j,breaks:ut,pedantic:lt};var pt={"&":"&amp;","<":"&lt;",">":"&gt;",'"':"&quot;","'":"&#39;"},fe=l=>pt[l];function O(l,e){if(e){if(m.escapeTest.test(l))return l.replace(m.escapeReplace,fe)}else if(m.escapeTestNoEncode.test(l))return l.replace(m.escapeReplaceNoEncode,fe);return l}function Y(l){try{l=encodeURI(l).replace(m.percentDecode,"%")}catch{return null}return l}function ee(l,e){let t=l.replace(m.findPipe,(r,i,o)=>{let u=!1,a=i;for(;--a>=0&&o[a]==="\\";)u=!u;return u?"|":" |"}),n=t.split(m.splitPipe),s=0;if(n[0].trim()||n.shift(),n.length>0&&!n.at(-1)?.trim()&&n.pop(),e)if(n.length>e)n.splice(e);else for(;n.length<e;)n.push("");for(;s<n.length;s++)n[s]=n[s].trim().replace(m.slashPipe,"|");return n}function L(l,e,t){let n=l.length;if(n===0)return"";let s=0;for(;s<n;){let r=l.charAt(n-s-1);if(r===e&&!t)s++;else if(r!==e&&t)s++;else break}return l.slice(0,n-s)}function te(l){let e=l.split(`
`),t=e.length-1;for(;t>=0&&m.blankLine.test(e[t]);)t--;return e.length-t<=2?l:e.slice(0,t+1).join(`
`)}function me(l,e){if(l.indexOf(e[1])===-1)return-1;let t=0;for(let n=0;n<l.length;n++)if(l[n]==="\\")n++;else if(l[n]===e[0])t++;else if(l[n]===e[1]&&(t--,t<0))return n;return t>0?-2:-1}function xe(l,e=0){let t=e,n="";for(let s of l)if(s==="	"){let r=4-t%4;n+=" ".repeat(r),t+=r}else n+=s,t++;return n}function be(l,e,t,n,s){let r=e.href,i=e.title||null,o=l[1].replace(s.other.outputLinkReplace,"$1");n.state.inLink=!0;let u={type:l[0].charAt(0)==="!"?"image":"link",raw:t,href:r,title:i,text:o,tokens:n.inlineTokens(o)};return n.state.inLink=!1,u}function ct(l,e,t){let n=l.match(t.other.indentCodeCompensation);if(n===null)return e;let s=n[1];return e.split(`
`).map(r=>{let i=r.match(t.other.beginningSpace);if(i===null)return r;let[o]=i;return o.length>=s.length?r.slice(s.length):r}).join(`
`)}var w=class{options;rules;lexer;constructor(e){this.options=e||T}space(e){let t=this.rules.block.newline.exec(e);if(t&&t[0].length>0)return{type:"space",raw:t[0]}}code(e){let t=this.rules.block.code.exec(e);if(t){let n=this.options.pedantic?t[0]:te(t[0]),s=n.replace(this.rules.other.codeRemoveIndent,"");return{type:"code",raw:n,codeBlockStyle:"indented",text:s}}}fences(e){let t=this.rules.block.fences.exec(e);if(t){let n=t[0],s=ct(n,t[3]||"",this.rules);return{type:"code",raw:n,lang:t[2]?t[2].trim().replace(this.rules.inline.anyPunctuation,"$1"):t[2],text:s}}}heading(e){let t=this.rules.block.heading.exec(e);if(t){let n=t[2].trim();if(this.rules.other.endingHash.test(n)){let s=L(n,"#");(this.options.pedantic||!s||this.rules.other.endingSpaceChar.test(s))&&(n=s.trim())}return{type:"heading",raw:L(t[0],`
`),depth:t[1].length,text:n,tokens:this.lexer.inline(n)}}}hr(e){let t=this.rules.block.hr.exec(e);if(t)return{type:"hr",raw:L(t[0],`
`)}}blockquote(e){let t=this.rules.block.blockquote.exec(e);if(t){let n=L(t[0],`
`).split(`
`),s="",r="",i=[];for(;n.length>0;){let o=!1,u=[],a;for(a=0;a<n.length;a++)if(this.rules.other.blockquoteStart.test(n[a]))u.push(n[a]),o=!0;else if(!o)u.push(n[a]);else break;n=n.slice(a);let c=u.join(`
`),p=c.replace(this.rules.other.blockquoteSetextReplace,`
    $1`).replace(this.rules.other.blockquoteSetextReplace2,"");s=s?`${s}
${c}`:c,r=r?`${r}
${p}`:p;let k=this.lexer.state.top;if(this.lexer.state.top=!0,this.lexer.blockTokens(p,i,!0),this.lexer.state.top=k,n.length===0)break;let h=i.at(-1);if(h?.type==="code")break;if(h?.type==="blockquote"){let R=h,f=R.raw+`
`+n.join(`
`),$=this.blockquote(f);i[i.length-1]=$,s=s.substring(0,s.length-R.raw.length)+$.raw,r=r.substring(0,r.length-R.text.length)+$.text;break}else if(h?.type==="list"){let R=h,f=R.raw+`
`+n.join(`
`),$=this.list(f);i[i.length-1]=$,s=s.substring(0,s.length-h.raw.length)+$.raw,r=r.substring(0,r.length-R.raw.length)+$.raw,n=f.substring(i.at(-1).raw.length).split(`
`);continue}}return{type:"blockquote",raw:s,tokens:i,text:r}}}list(e){let t=this.rules.block.list.exec(e);if(t){let n=t[1].trim(),s=n.length>1,r={type:"list",raw:"",ordered:s,start:s?+n.slice(0,-1):"",loose:!1,items:[]};n=s?`\\d{1,9}\\${n.slice(-1)}`:`\\${n}`,this.options.pedantic&&(n=s?n:"[*+-]");let i=this.rules.other.listItemRegex(n),o=!1;for(;e;){let a=!1,c="",p="";if(!(t=i.exec(e))||this.rules.block.hr.test(e))break;c=t[0],e=e.substring(c.length);let k=xe(t[2].split(`
`,1)[0],t[1].length),h=e.split(`
`,1)[0],R=!k.trim(),f=0;if(this.options.pedantic?(f=2,p=k.trimStart()):R?f=t[1].length+1:(f=k.search(this.rules.other.nonSpaceChar),f=f>4?1:f,p=k.slice(f),f+=t[1].length),R&&this.rules.other.blankLine.test(h)&&(c+=h+`
`,e=e.substring(h.length+1),a=!0),!a){let $=this.rules.other.nextBulletRegex(f),ne=this.rules.other.hrRegex(f),re=this.rules.other.fencesBeginRegex(f),se=this.rules.other.headingBeginRegex(f),Re=this.rules.other.htmlBeginRegex(f),Te=this.rules.other.blockquoteBeginRegex(f);for(;e;){let G=e.split(`
`,1)[0],B;if(h=G,this.options.pedantic?(h=h.replace(this.rules.other.listReplaceNesting,"  "),B=h):B=h.replace(this.rules.other.tabCharGlobal,"    "),re.test(h)||se.test(h)||Re.test(h)||Te.test(h)||$.test(h)||ne.test(h))break;if(B.search(this.rules.other.nonSpaceChar)>=f||!h.trim())p+=`
`+B.slice(f);else{if(R||k.replace(this.rules.other.tabCharGlobal,"    ").search(this.rules.other.nonSpaceChar)>=4||re.test(k)||se.test(k)||ne.test(k))break;p+=`
`+h}R=!h.trim(),c+=G+`
`,e=e.substring(G.length+1),k=B.slice(f)}}r.loose||(o?r.loose=!0:this.rules.other.doubleBlankLine.test(c)&&(o=!0)),r.items.push({type:"list_item",raw:c,task:!!this.options.gfm&&this.rules.other.listIsTask.test(p),loose:!1,text:p,tokens:[]}),r.raw+=c}let u=r.items.at(-1);if(u)u.raw=u.raw.trimEnd(),u.text=u.text.trimEnd();else return;r.raw=r.raw.trimEnd();for(let a of r.items){this.lexer.state.top=!1,a.tokens=this.lexer.blockTokens(a.text,[]);let c=a.tokens[0];if(a.task&&(c?.type==="text"||c?.type==="paragraph")){a.text=a.text.replace(this.rules.other.listReplaceTask,""),c.raw=c.raw.replace(this.rules.other.listReplaceTask,""),c.text=c.text.replace(this.rules.other.listReplaceTask,"");for(let k=this.lexer.inlineQueue.length-1;k>=0;k--)if(this.rules.other.listIsTask.test(this.lexer.inlineQueue[k].src)){this.lexer.inlineQueue[k].src=this.lexer.inlineQueue[k].src.replace(this.rules.other.listReplaceTask,"");break}let p=this.rules.other.listTaskCheckbox.exec(a.raw);if(p){let k={type:"checkbox",raw:p[0]+" ",checked:p[0]!=="[ ]"};a.checked=k.checked,r.loose?a.tokens[0]&&["paragraph","text"].includes(a.tokens[0].type)&&"tokens"in a.tokens[0]&&a.tokens[0].tokens?(a.tokens[0].raw=k.raw+a.tokens[0].raw,a.tokens[0].text=k.raw+a.tokens[0].text,a.tokens[0].tokens.unshift(k)):a.tokens.unshift({type:"paragraph",raw:k.raw,text:k.raw,tokens:[k]}):a.tokens.unshift(k)}}else a.task&&(a.task=!1);if(!r.loose){let p=a.tokens.filter(h=>h.type==="space"),k=p.length>0&&p.some(h=>this.rules.other.anyLine.test(h.raw));r.loose=k}}if(r.loose)for(let a of r.items){a.loose=!0;for(let c of a.tokens)c.type==="text"&&(c.type="paragraph")}return r}}html(e){let t=this.rules.block.html.exec(e);if(t){let n=te(t[0]);return{type:"html",block:!0,raw:n,pre:t[1]==="pre"||t[1]==="script"||t[1]==="style",text:n}}}def(e){let t=this.rules.block.def.exec(e);if(t){let n=t[1].toLowerCase().replace(this.rules.other.multipleSpaceGlobal," "),s=t[2]?t[2].replace(this.rules.other.hrefBrackets,"$1").replace(this.rules.inline.anyPunctuation,"$1"):"",r=t[3]?t[3].substring(1,t[3].length-1).replace(this.rules.inline.anyPunctuation,"$1"):t[3];return{type:"def",tag:n,raw:L(t[0],`
`),href:s,title:r}}}table(e){let t=this.rules.block.table.exec(e);if(!t||!this.rules.other.tableDelimiter.test(t[2]))return;let n=ee(t[1]),s=t[2].replace(this.rules.other.tableAlignChars,"").split("|"),r=t[3]?.trim()?t[3].replace(this.rules.other.tableRowBlankLine,"").split(`
`):[],i={type:"table",raw:L(t[0],`
`),header:[],align:[],rows:[]};if(n.length===s.length){for(let o of s)this.rules.other.tableAlignRight.test(o)?i.align.push("right"):this.rules.other.tableAlignCenter.test(o)?i.align.push("center"):this.rules.other.tableAlignLeft.test(o)?i.align.push("left"):i.align.push(null);for(let o=0;o<n.length;o++)i.header.push({text:n[o],tokens:this.lexer.inline(n[o]),header:!0,align:i.align[o]});for(let o of r)i.rows.push(ee(o,i.header.length).map((u,a)=>({text:u,tokens:this.lexer.inline(u),header:!1,align:i.align[a]})));return i}}lheading(e){let t=this.rules.block.lheading.exec(e);if(t){let n=t[1].trim();return{type:"heading",raw:L(t[0],`
`),depth:t[2].charAt(0)==="="?1:2,text:n,tokens:this.lexer.inline(n)}}}paragraph(e){let t=this.rules.block.paragraph.exec(e);if(t){let n=t[1].charAt(t[1].length-1)===`
`?t[1].slice(0,-1):t[1];return{type:"paragraph",raw:t[0],text:n,tokens:this.lexer.inline(n)}}}text(e){let t=this.rules.block.text.exec(e);if(t)return{type:"text",raw:t[0],text:t[0],tokens:this.lexer.inline(t[0])}}escape(e){let t=this.rules.inline.escape.exec(e);if(t)return{type:"escape",raw:t[0],text:t[1]}}tag(e){let t=this.rules.inline.tag.exec(e);if(t)return!this.lexer.state.inLink&&this.rules.other.startATag.test(t[0])?this.lexer.state.inLink=!0:this.lexer.state.inLink&&this.rules.other.endATag.test(t[0])&&(this.lexer.state.inLink=!1),!this.lexer.state.inRawBlock&&this.rules.other.startPreScriptTag.test(t[0])?this.lexer.state.inRawBlock=!0:this.lexer.state.inRawBlock&&this.rules.other.endPreScriptTag.test(t[0])&&(this.lexer.state.inRawBlock=!1),{type:"html",raw:t[0],inLink:this.lexer.state.inLink,inRawBlock:this.lexer.state.inRawBlock,block:!1,text:t[0]}}link(e){let t=this.rules.inline.link.exec(e);if(t){let n=t[2].trim();if(!this.options.pedantic&&this.rules.other.startAngleBracket.test(n)){if(!this.rules.other.endAngleBracket.test(n))return;let i=L(n.slice(0,-1),"\\");if((n.length-i.length)%2===0)return}else{let i=me(t[2],"()");if(i===-2)return;if(i>-1){let u=(t[0].indexOf("!")===0?5:4)+t[1].length+i;t[2]=t[2].substring(0,i),t[0]=t[0].substring(0,u).trim(),t[3]=""}}let s=t[2],r="";if(this.options.pedantic){let i=this.rules.other.pedanticHrefTitle.exec(s);i&&(s=i[1],r=i[3])}else r=t[3]?t[3].slice(1,-1):"";return s=s.trim(),this.rules.other.startAngleBracket.test(s)&&(this.options.pedantic&&!this.rules.other.endAngleBracket.test(n)?s=s.slice(1):s=s.slice(1,-1)),be(t,{href:s&&s.replace(this.rules.inline.anyPunctuation,"$1"),title:r&&r.replace(this.rules.inline.anyPunctuation,"$1")},t[0],this.lexer,this.rules)}}reflink(e,t){let n;if((n=this.rules.inline.reflink.exec(e))||(n=this.rules.inline.nolink.exec(e))){let s=(n[2]||n[1]).replace(this.rules.other.multipleSpaceGlobal," "),r=t[s.toLowerCase()];if(!r){let i=n[0].charAt(0);return{type:"text",raw:i,text:i}}return be(n,r,n[0],this.lexer,this.rules)}}emStrong(e,t,n=""){let s=this.rules.inline.emStrongLDelim.exec(e);if(!s||!s[1]&&!s[2]&&!s[3]&&!s[4]||s[4]&&n.match(this.rules.other.unicodeAlphaNumeric))return;if(!(s[1]||s[3]||"")||!n||this.rules.inline.punctuation.exec(n)){let i=[...s[0]].length-1,o,u,a=i,c=0,p=s[0][0]==="*"?this.rules.inline.emStrongRDelimAst:this.rules.inline.emStrongRDelimUnd;for(p.lastIndex=0,t=t.slice(-1*e.length+i);(s=p.exec(t))!==null;){if(o=s[1]||s[2]||s[3]||s[4]||s[5]||s[6],!o)continue;if(u=[...o].length,s[3]||s[4]){a+=u;continue}else if((s[5]||s[6])&&i%3&&!((i+u)%3)){c+=u;continue}if(a-=u,a>0)continue;u=Math.min(u,u+a+c);let k=[...s[0]][0].length,h=e.slice(0,i+s.index+k+u);if(Math.min(i,u)%2){let f=h.slice(1,-1);return{type:"em",raw:h,text:f,tokens:this.lexer.inlineTokens(f)}}let R=h.slice(2,-2);return{type:"strong",raw:h,text:R,tokens:this.lexer.inlineTokens(R)}}}}codespan(e){let t=this.rules.inline.code.exec(e);if(t){let n=t[2].replace(this.rules.other.newLineCharGlobal," "),s=this.rules.other.nonSpaceChar.test(n),r=this.rules.other.startingSpaceChar.test(n)&&this.rules.other.endingSpaceChar.test(n);return s&&r&&(n=n.substring(1,n.length-1)),{type:"codespan",raw:t[0],text:n}}}br(e){let t=this.rules.inline.br.exec(e);if(t)return{type:"br",raw:t[0]}}del(e,t,n=""){let s=this.rules.inline.delLDelim.exec(e);if(!s)return;if(!(s[1]||"")||!n||this.rules.inline.punctuation.exec(n)){let i=[...s[0]].length-1,o,u,a=i,c=this.rules.inline.delRDelim;for(c.lastIndex=0,t=t.slice(-1*e.length+i);(s=c.exec(t))!==null;){if(o=s[1]||s[2]||s[3]||s[4]||s[5]||s[6],!o||(u=[...o].length,u!==i))continue;if(s[3]||s[4]){a+=u;continue}if(a-=u,a>0)continue;u=Math.min(u,u+a);let p=[...s[0]][0].length,k=e.slice(0,i+s.index+p+u),h=k.slice(i,-i);return{type:"del",raw:k,text:h,tokens:this.lexer.inlineTokens(h)}}}}autolink(e){let t=this.rules.inline.autolink.exec(e);if(t){let n,s;return t[2]==="@"?(n=t[1],s="mailto:"+n):(n=t[1],s=n),{type:"link",raw:t[0],text:n,href:s,tokens:[{type:"text",raw:n,text:n}]}}}url(e){let t;if(t=this.rules.inline.url.exec(e)){let n,s;if(t[2]==="@")n=t[0],s="mailto:"+n;else{let r;do r=t[0],t[0]=this.rules.inline._backpedal.exec(t[0])?.[0]??"";while(r!==t[0]);n=t[0],t[1]==="www."?s="http://"+t[0]:s=t[0]}return{type:"link",raw:t[0],text:n,href:s,tokens:[{type:"text",raw:n,text:n}]}}}inlineText(e){let t=this.rules.inline.text.exec(e);if(t){let n=this.lexer.state.inRawBlock;return{type:"text",raw:t[0],text:t[0],escaped:n}}}};var x=class l{tokens;options;state;inlineQueue;tokenizer;constructor(e){this.tokens=[],this.tokens.links=Object.create(null),this.options=e||T,this.options.tokenizer=this.options.tokenizer||new w,this.tokenizer=this.options.tokenizer,this.tokenizer.options=this.options,this.tokenizer.lexer=this,this.inlineQueue=[],this.state={inLink:!1,inRawBlock:!1,top:!0};let t={other:m,block:q.normal,inline:A.normal};this.options.pedantic?(t.block=q.pedantic,t.inline=A.pedantic):this.options.gfm&&(t.block=q.gfm,this.options.breaks?t.inline=A.breaks:t.inline=A.gfm),this.tokenizer.rules=t}static get rules(){return{block:q,inline:A}}static lex(e,t){return new l(t).lex(e)}static lexInline(e,t){return new l(t).inlineTokens(e)}lex(e){e=e.replace(m.carriageReturn,`
`),this.blockTokens(e,this.tokens);for(let t=0;t<this.inlineQueue.length;t++){let n=this.inlineQueue[t];this.inlineTokens(n.src,n.tokens)}return this.inlineQueue=[],this.tokens}blockTokens(e,t=[],n=!1){this.tokenizer.lexer=this,this.options.pedantic&&(e=e.replace(m.tabCharGlobal,"    ").replace(m.spaceLine,""));let s=1/0;for(;e;){if(e.length<s)s=e.length;else{this.infiniteLoopError(e.charCodeAt(0));break}let r;if(this.options.extensions?.block?.some(o=>(r=o.call({lexer:this},e,t))?(e=e.substring(r.raw.length),t.push(r),!0):!1))continue;if(r=this.tokenizer.space(e)){e=e.substring(r.raw.length);let o=t.at(-1);r.raw.length===1&&o!==void 0?o.raw+=`
`:t.push(r);continue}if(r=this.tokenizer.code(e)){e=e.substring(r.raw.length);let o=t.at(-1);o?.type==="paragraph"||o?.type==="text"?(o.raw+=(o.raw.endsWith(`
`)?"":`
`)+r.raw,o.text+=`
`+r.text,this.inlineQueue.at(-1).src=o.text):t.push(r);continue}if(r=this.tokenizer.fences(e)){e=e.substring(r.raw.length),t.push(r);continue}if(r=this.tokenizer.heading(e)){e=e.substring(r.raw.length),t.push(r);continue}if(r=this.tokenizer.hr(e)){e=e.substring(r.raw.length),t.push(r);continue}if(r=this.tokenizer.blockquote(e)){e=e.substring(r.raw.length),t.push(r);continue}if(r=this.tokenizer.list(e)){e=e.substring(r.raw.length),t.push(r);continue}if(r=this.tokenizer.html(e)){e=e.substring(r.raw.length),t.push(r);continue}if(r=this.tokenizer.def(e)){e=e.substring(r.raw.length);let o=t.at(-1);o?.type==="paragraph"||o?.type==="text"?(o.raw+=(o.raw.endsWith(`
`)?"":`
`)+r.raw,o.text+=`
`+r.raw,this.inlineQueue.at(-1).src=o.text):this.tokens.links[r.tag]||(this.tokens.links[r.tag]={href:r.href,title:r.title},t.push(r));continue}if(r=this.tokenizer.table(e)){e=e.substring(r.raw.length),t.push(r);continue}if(r=this.tokenizer.lheading(e)){e=e.substring(r.raw.length),t.push(r);continue}let i=e;if(this.options.extensions?.startBlock){let o=1/0,u=e.slice(1),a;this.options.extensions.startBlock.forEach(c=>{a=c.call({lexer:this},u),typeof a=="number"&&a>=0&&(o=Math.min(o,a))}),o<1/0&&o>=0&&(i=e.substring(0,o+1))}if(this.state.top&&(r=this.tokenizer.paragraph(i))){let o=t.at(-1);n&&o?.type==="paragraph"?(o.raw+=(o.raw.endsWith(`
`)?"":`
`)+r.raw,o.text+=`
`+r.text,this.inlineQueue.pop(),this.inlineQueue.at(-1).src=o.text):t.push(r),n=i.length!==e.length,e=e.substring(r.raw.length);continue}if(r=this.tokenizer.text(e)){e=e.substring(r.raw.length);let o=t.at(-1);o?.type==="text"?(o.raw+=(o.raw.endsWith(`
`)?"":`
`)+r.raw,o.text+=`
`+r.text,this.inlineQueue.pop(),this.inlineQueue.at(-1).src=o.text):t.push(r);continue}if(e){this.infiniteLoopError(e.charCodeAt(0));break}}return this.state.top=!0,t}inline(e,t=[]){return this.inlineQueue.push({src:e,tokens:t}),t}inlineTokens(e,t=[]){this.tokenizer.lexer=this;let n=e,s=null;if(this.tokens.links){let a=Object.keys(this.tokens.links);if(a.length>0)for(;(s=this.tokenizer.rules.inline.reflinkSearch.exec(n))!==null;)a.includes(s[0].slice(s[0].lastIndexOf("[")+1,-1))&&(n=n.slice(0,s.index)+"["+"a".repeat(s[0].length-2)+"]"+n.slice(this.tokenizer.rules.inline.reflinkSearch.lastIndex))}for(;(s=this.tokenizer.rules.inline.anyPunctuation.exec(n))!==null;)n=n.slice(0,s.index)+"++"+n.slice(this.tokenizer.rules.inline.anyPunctuation.lastIndex);let r;for(;(s=this.tokenizer.rules.inline.blockSkip.exec(n))!==null;)r=s[2]?s[2].length:0,n=n.slice(0,s.index+r)+"["+"a".repeat(s[0].length-r-2)+"]"+n.slice(this.tokenizer.rules.inline.blockSkip.lastIndex);n=this.options.hooks?.emStrongMask?.call({lexer:this},n)??n;let i=!1,o="",u=1/0;for(;e;){if(e.length<u)u=e.length;else{this.infiniteLoopError(e.charCodeAt(0));break}i||(o=""),i=!1;let a;if(this.options.extensions?.inline?.some(p=>(a=p.call({lexer:this},e,t))?(e=e.substring(a.raw.length),t.push(a),!0):!1))continue;if(a=this.tokenizer.escape(e)){e=e.substring(a.raw.length),t.push(a);continue}if(a=this.tokenizer.tag(e)){e=e.substring(a.raw.length),t.push(a);continue}if(a=this.tokenizer.link(e)){e=e.substring(a.raw.length),t.push(a);continue}if(a=this.tokenizer.reflink(e,this.tokens.links)){e=e.substring(a.raw.length);let p=t.at(-1);a.type==="text"&&p?.type==="text"?(p.raw+=a.raw,p.text+=a.text):t.push(a);continue}if(a=this.tokenizer.emStrong(e,n,o)){e=e.substring(a.raw.length),t.push(a);continue}if(a=this.tokenizer.codespan(e)){e=e.substring(a.raw.length),t.push(a);continue}if(a=this.tokenizer.br(e)){e=e.substring(a.raw.length),t.push(a);continue}if(a=this.tokenizer.del(e,n,o)){e=e.substring(a.raw.length),t.push(a);continue}if(a=this.tokenizer.autolink(e)){e=e.substring(a.raw.length),t.push(a);continue}if(!this.state.inLink&&(a=this.tokenizer.url(e))){e=e.substring(a.raw.length),t.push(a);continue}let c=e;if(this.options.extensions?.startInline){let p=1/0,k=e.slice(1),h;this.options.extensions.startInline.forEach(R=>{h=R.call({lexer:this},k),typeof h=="number"&&h>=0&&(p=Math.min(p,h))}),p<1/0&&p>=0&&(c=e.substring(0,p+1))}if(a=this.tokenizer.inlineText(c)){e=e.substring(a.raw.length),a.raw.slice(-1)!=="_"&&(o=a.raw.slice(-1)),i=!0;let p=t.at(-1);p?.type==="text"?(p.raw+=a.raw,p.text+=a.text):t.push(a);continue}if(e){this.infiniteLoopError(e.charCodeAt(0));break}}return t}infiniteLoopError(e){let t="Infinite loop on byte: "+e;if(this.options.silent)console.error(t);else throw new Error(t)}};var y=class{options;parser;constructor(e){this.options=e||T}space(e){return""}code({text:e,lang:t,escaped:n}){let s=(t||"").match(m.notSpaceStart)?.[0],r=e.replace(m.endingNewline,"")+`
`;return s?'<pre><code class="language-'+O(s)+'">'+(n?r:O(r,!0))+`</code></pre>
`:"<pre><code>"+(n?r:O(r,!0))+`</code></pre>
`}blockquote({tokens:e}){return`<blockquote>
${this.parser.parse(e)}</blockquote>
`}html({text:e}){return e}def(e){return""}heading({tokens:e,depth:t}){return`<h${t}>${this.parser.parseInline(e)}</h${t}>
`}hr(e){return`<hr>
`}list(e){let t=e.ordered,n=e.start,s="";for(let o=0;o<e.items.length;o++){let u=e.items[o];s+=this.listitem(u)}let r=t?"ol":"ul",i=t&&n!==1?' start="'+n+'"':"";return"<"+r+i+`>
`+s+"</"+r+`>
`}listitem(e){return`<li>${this.parser.parse(e.tokens)}</li>
`}checkbox({checked:e}){return"<input "+(e?'checked="" ':"")+'disabled="" type="checkbox"> '}paragraph({tokens:e}){return`<p>${this.parser.parseInline(e)}</p>
`}table(e){let t="",n="";for(let r=0;r<e.header.length;r++)n+=this.tablecell(e.header[r]);t+=this.tablerow({text:n});let s="";for(let r=0;r<e.rows.length;r++){let i=e.rows[r];n="";for(let o=0;o<i.length;o++)n+=this.tablecell(i[o]);s+=this.tablerow({text:n})}return s&&(s=`<tbody>${s}</tbody>`),`<table>
<thead>
`+t+`</thead>
`+s+`</table>
`}tablerow({text:e}){return`<tr>
${e}</tr>
`}tablecell(e){let t=this.parser.parseInline(e.tokens),n=e.header?"th":"td";return(e.align?`<${n} align="${e.align}">`:`<${n}>`)+t+`</${n}>
`}strong({tokens:e}){return`<strong>${this.parser.parseInline(e)}</strong>`}em({tokens:e}){return`<em>${this.parser.parseInline(e)}</em>`}codespan({text:e}){return`<code>${O(e,!0)}</code>`}br(e){return"<br>"}del({tokens:e}){return`<del>${this.parser.parseInline(e)}</del>`}link({href:e,title:t,tokens:n}){let s=this.parser.parseInline(n),r=Y(e);if(r===null)return s;e=r;let i='<a href="'+e+'"';return t&&(i+=' title="'+O(t)+'"'),i+=">"+s+"</a>",i}image({href:e,title:t,text:n,tokens:s}){s&&(n=this.parser.parseInline(s,this.parser.textRenderer));let r=Y(e);if(r===null)return O(n);e=r;let i=`<img src="${e}" alt="${O(n)}"`;return t&&(i+=` title="${O(t)}"`),i+=">",i}text(e){return"tokens"in e&&e.tokens?this.parser.parseInline(e.tokens):"escaped"in e&&e.escaped?e.text:O(e.text)}};var S=class{strong({text:e}){return e}em({text:e}){return e}codespan({text:e}){return e}del({text:e}){return e}html({text:e}){return e}text({text:e}){return e}link({text:e}){return""+e}image({text:e}){return""+e}br(){return""}checkbox({raw:e}){return e}};var b=class l{options;renderer;textRenderer;constructor(e){this.options=e||T,this.options.renderer=this.options.renderer||new y,this.renderer=this.options.renderer,this.renderer.options=this.options,this.renderer.parser=this,this.textRenderer=new S}static parse(e,t){return new l(t).parse(e)}static parseInline(e,t){return new l(t).parseInline(e)}parse(e){this.renderer.parser=this;let t="";for(let n=0;n<e.length;n++){let s=e[n];if(this.options.extensions?.renderers?.[s.type]){let i=s,o=this.options.extensions.renderers[i.type].call({parser:this},i);if(o!==!1||!["space","hr","heading","code","table","blockquote","list","html","def","paragraph","text"].includes(i.type)){t+=o||"";continue}}let r=s;switch(r.type){case"space":{t+=this.renderer.space(r);break}case"hr":{t+=this.renderer.hr(r);break}case"heading":{t+=this.renderer.heading(r);break}case"code":{t+=this.renderer.code(r);break}case"table":{t+=this.renderer.table(r);break}case"blockquote":{t+=this.renderer.blockquote(r);break}case"list":{t+=this.renderer.list(r);break}case"checkbox":{t+=this.renderer.checkbox(r);break}case"html":{t+=this.renderer.html(r);break}case"def":{t+=this.renderer.def(r);break}case"paragraph":{t+=this.renderer.paragraph(r);break}case"text":{t+=this.renderer.text(r);break}default:{let i='Token with "'+r.type+'" type was not found.';if(this.options.silent)return console.error(i),"";throw new Error(i)}}}return t}parseInline(e,t=this.renderer){this.renderer.parser=this;let n="";for(let s=0;s<e.length;s++){let r=e[s];if(this.options.extensions?.renderers?.[r.type]){let o=this.options.extensions.renderers[r.type].call({parser:this},r);if(o!==!1||!["escape","html","link","image","strong","em","codespan","br","del","text"].includes(r.type)){n+=o||"";continue}}let i=r;switch(i.type){case"escape":{n+=t.text(i);break}case"html":{n+=t.html(i);break}case"link":{n+=t.link(i);break}case"image":{n+=t.image(i);break}case"checkbox":{n+=t.checkbox(i);break}case"strong":{n+=t.strong(i);break}case"em":{n+=t.em(i);break}case"codespan":{n+=t.codespan(i);break}case"br":{n+=t.br(i);break}case"del":{n+=t.del(i);break}case"text":{n+=t.text(i);break}default:{let o='Token with "'+i.type+'" type was not found.';if(this.options.silent)return console.error(o),"";throw new Error(o)}}}return n}};var P=class{options;block;constructor(e){this.options=e||T}static passThroughHooks=new Set(["preprocess","postprocess","processAllTokens","emStrongMask"]);static passThroughHooksRespectAsync=new Set(["preprocess","postprocess","processAllTokens"]);preprocess(e){return e}postprocess(e){return e}processAllTokens(e){return e}emStrongMask(e){return e}provideLexer(e=this.block){return e?x.lex:x.lexInline}provideParser(e=this.block){return e?b.parse:b.parseInline}};var C=class{defaults=_();options=this.setOptions;parse=this.parseMarkdown(!0);parseInline=this.parseMarkdown(!1);Parser=b;Renderer=y;TextRenderer=S;Lexer=x;Tokenizer=w;Hooks=P;constructor(...e){this.use(...e)}walkTokens(e,t){let n=[];for(let s of e)switch(n=n.concat(t.call(this,s)),s.type){case"table":{let r=s;for(let i of r.header)n=n.concat(this.walkTokens(i.tokens,t));for(let i of r.rows)for(let o of i)n=n.concat(this.walkTokens(o.tokens,t));break}case"list":{let r=s;n=n.concat(this.walkTokens(r.items,t));break}default:{let r=s;this.defaults.extensions?.childTokens?.[r.type]?this.defaults.extensions.childTokens[r.type].forEach(i=>{let o=r[i].flat(1/0);n=n.concat(this.walkTokens(o,t))}):r.tokens&&(n=n.concat(this.walkTokens(r.tokens,t)))}}return n}use(...e){let t=this.defaults.extensions||{renderers:{},childTokens:{}};return e.forEach(n=>{let s={...n};if(s.async=this.defaults.async||s.async||!1,n.extensions&&(n.extensions.forEach(r=>{if(!r.name)throw new Error("extension name required");if("renderer"in r){let i=t.renderers[r.name];i?t.renderers[r.name]=function(...o){let u=r.renderer.apply(this,o);return u===!1&&(u=i.apply(this,o)),u}:t.renderers[r.name]=r.renderer}if("tokenizer"in r){if(!r.level||r.level!=="block"&&r.level!=="inline")throw new Error("extension level must be 'block' or 'inline'");let i=t[r.level];i?i.unshift(r.tokenizer):t[r.level]=[r.tokenizer],r.start&&(r.level==="block"?t.startBlock?t.startBlock.push(r.start):t.startBlock=[r.start]:r.level==="inline"&&(t.startInline?t.startInline.push(r.start):t.startInline=[r.start]))}"childTokens"in r&&r.childTokens&&(t.childTokens[r.name]=r.childTokens)}),s.extensions=t),n.renderer){let r=this.defaults.renderer||new y(this.defaults);for(let i in n.renderer){if(!(i in r))throw new Error(`renderer '${i}' does not exist`);if(["options","parser"].includes(i))continue;let o=i,u=n.renderer[o],a=r[o];r[o]=(...c)=>{let p=u.apply(r,c);return p===!1&&(p=a.apply(r,c)),p||""}}s.renderer=r}if(n.tokenizer){let r=this.defaults.tokenizer||new w(this.defaults);for(let i in n.tokenizer){if(!(i in r))throw new Error(`tokenizer '${i}' does not exist`);if(["options","rules","lexer"].includes(i))continue;let o=i,u=n.tokenizer[o],a=r[o];r[o]=(...c)=>{let p=u.apply(r,c);return p===!1&&(p=a.apply(r,c)),p}}s.tokenizer=r}if(n.hooks){let r=this.defaults.hooks||new P;for(let i in n.hooks){if(!(i in r))throw new Error(`hook '${i}' does not exist`);if(["options","block"].includes(i))continue;let o=i,u=n.hooks[o],a=r[o];P.passThroughHooks.has(i)?r[o]=c=>{if(this.defaults.async&&P.passThroughHooksRespectAsync.has(i))return(async()=>{let k=await u.call(r,c);return a.call(r,k)})();let p=u.call(r,c);return a.call(r,p)}:r[o]=(...c)=>{if(this.defaults.async)return(async()=>{let k=await u.apply(r,c);return k===!1&&(k=await a.apply(r,c)),k})();let p=u.apply(r,c);return p===!1&&(p=a.apply(r,c)),p}}s.hooks=r}if(n.walkTokens){let r=this.defaults.walkTokens,i=n.walkTokens;s.walkTokens=function(o){let u=[];return u.push(i.call(this,o)),r&&(u=u.concat(r.call(this,o))),u}}this.defaults={...this.defaults,...s}}),this}setOptions(e){return this.defaults={...this.defaults,...e},this}lexer(e,t){return x.lex(e,t??this.defaults)}parser(e,t){return b.parse(e,t??this.defaults)}parseMarkdown(e){return(n,s)=>{let r={...s},i={...this.defaults,...r},o=this.onError(!!i.silent,!!i.async);if(this.defaults.async===!0&&r.async===!1)return o(new Error("marked(): The async option was set to true by an extension. Remove async: false from the parse options object to return a Promise."));if(typeof n>"u"||n===null)return o(new Error("marked(): input parameter is undefined or null"));if(typeof n!="string")return o(new Error("marked(): input parameter is of type "+Object.prototype.toString.call(n)+", string expected"));if(i.hooks&&(i.hooks.options=i,i.hooks.block=e),i.async)return(async()=>{let u=i.hooks?await i.hooks.preprocess(n):n,c=await(i.hooks?await i.hooks.provideLexer(e):e?x.lex:x.lexInline)(u,i),p=i.hooks?await i.hooks.processAllTokens(c):c;i.walkTokens&&await Promise.all(this.walkTokens(p,i.walkTokens));let h=await(i.hooks?await i.hooks.provideParser(e):e?b.parse:b.parseInline)(p,i);return i.hooks?await i.hooks.postprocess(h):h})().catch(o);try{i.hooks&&(n=i.hooks.preprocess(n));let a=(i.hooks?i.hooks.provideLexer(e):e?x.lex:x.lexInline)(n,i);i.hooks&&(a=i.hooks.processAllTokens(a)),i.walkTokens&&this.walkTokens(a,i.walkTokens);let p=(i.hooks?i.hooks.provideParser(e):e?b.parse:b.parseInline)(a,i);return i.hooks&&(p=i.hooks.postprocess(p)),p}catch(u){return o(u)}}}onError(e,t){return n=>{if(n.message+=`
Please report this to https://github.com/markedjs/marked.`,e){let s="<p>An error occurred:</p><pre>"+O(n.message+"",!0)+"</pre>";return t?Promise.resolve(s):s}if(t)return Promise.reject(n);throw n}}};var M=new C;function g(l,e){return M.parse(l,e)}g.options=g.setOptions=function(l){return M.setOptions(l),g.defaults=M.defaults,Q(g.defaults),g};g.getDefaults=_;g.defaults=T;g.use=function(...l){return M.use(...l),g.defaults=M.defaults,Q(g.defaults),g};g.walkTokens=function(l,e){return M.walkTokens(l,e)};g.parseInline=M.parseInline;g.Parser=b;g.parser=b.parse;g.Renderer=y;g.TextRenderer=S;g.Lexer=x;g.lexer=x.lex;g.Tokenizer=w;g.Hooks=P;g.parse=g;var ht=g.options,kt=g.setOptions,dt=g.use,gt=g.walkTokens,ft=g.parseInline,mt=g,xt=b.parse,bt=x.lex;

if(__exports != exports)module.exports = exports;return module.exports}));
</script>
<style>
/* =========================================================================
   DESIGN TOKENS — "Apple, but with structure"
   Light mode  : warm off-white window, white cards with VISIBLE 1px borders
                 so each card reads as a contained document. This is the
                 App Store / Settings / Wallet look — Apple uses borders
                 generously when something is meant to look "enclosed".
   Dark mode   : dark gray window (#1c1c1e), elevated cards (#2c2c2e),
                 visible borders (#3a3a3c). NOT pure black — that hurts
                 the eyes and is only used by iOS for OLED at the OS level.
                 We never use #000 for surfaces.
   Performance : zero box-shadow, zero backdrop-filter, zero animated
                 transforms except a single translate on the segmented
                 thumb. Borders are 1px, no anti-aliased stacks.
   ========================================================================= */
:root{
  color-scheme: light;

  /* Surfaces (light) — each step up is a slightly lighter, more saturated
     white. Cards float on the window by being brighter AND having a border. */
  --window:      #e8e8ed;   /* warm gray behind everything (like macOS gray6) */
  --window-2:    #efeff2;   /* slightly brighter — used for sidebar */
  --panel:       #ffffff;   /* card surface */
  --panel-2:     #f7f7f9;   /* alternate card surface (modals, popovers) */
  --well:        #efeff4;   /* inset field (search box, chip row) */

  /* Visible borders — this is the "structure" the user asked for.
     They're real colors, not transparent grays, so they're clearly visible. */
  --border:      #d4d4dc;   /* card border on the window */
  --border-2:    #c2c2cb;   /* slightly darker, for important cards */
  --border-soft: #e2e2e8;   /* subtle row separator */

  /* Text */
  --label:       #111114;   /* primary — near-black, high contrast */
  --label-2:     #3a3a40;   /* secondary — readable on white */
  --label-3:     #6e6e76;   /* tertiary — used for hints */
  --label-4:     #98989e;   /* quaternary — disabled, subtle */

  /* Press / hover */
  --press:       rgba(0,0,0,.05);
  --press-2:     rgba(0,0,0,.09);

  /* Apple system colors (light) */
  --blue:        #007aff;
  --blue-press:  #006fe6;
  --blue-fg:     #ffffff;
  --blue-soft:   #e5f1ff;   /* tinted blue fill, not transparent */
  --blue-quiet:  #f0f6ff;

  --green:       #28a745;
  --green-soft:  #e3f6e8;
  --green-quiet: #eef9f1;

  --red:         #ff3b30;
  --red-soft:    #ffe9e7;
  --red-quiet:   #fff1ef;

  --orange:      #ff9500;
  --orange-soft: #fff1de;
  --warn:        #8a4b00;
  --error:       #b3261e;

  /* Type — proper system font stack */
  --font: "SF Pro Text", -apple-system, BlinkMacSystemFont, "Segoe UI Variable", "Segoe UI",
          Roboto, "Helvetica Neue", Helvetica, Arial, system-ui, sans-serif;
  --font-display: "SF Pro Display", -apple-system, BlinkMacSystemFont, "Segoe UI Variable", "Segoe UI",
                  Roboto, "Helvetica Neue", Helvetica, Arial, system-ui, sans-serif;
  --mono: "SF Mono", ui-monospace, SFMono-Regular, Menlo, Consolas, "Liberation Mono", monospace;

  /* Motion — one shared pair of easing curves so every surface moves alike.
     Both decelerate (fast start, soft landing), which reads as "smooth" without
     needing longer durations or any extra painted frames. */
  --ease-out:   cubic-bezier(.25,.46,.45,.94);
  --ease-glide: cubic-bezier(.32,.72,.28,1);
}

body.dark{
  color-scheme: dark;

  --window:      #1c1c1e;   /* real macOS dark window gray, not #000 */
  --window-2:    #232326;   /* sidebar, slightly raised */
  --panel:       #2c2c2e;   /* card */
  --panel-2:     #2a2a2c;   /* modal/popover */
  --well:        #232326;   /* inset field */

  --border:      #3a3a3c;   /* visible border between dark grays */
  --border-2:    #48484a;
  --border-soft: #2f2f32;

  --label:       #f5f5f7;
  --label-2:     #d8d8de;
  --label-3:     #98989e;
  --label-4:     #6e6e76;

  --press:       rgba(255,255,255,.07);
  --press-2:     rgba(255,255,255,.12);

  --blue:        #0a84ff;
  --blue-press:  #2994ff;
  --blue-soft:   rgba(10,132,255,.20);
  --blue-quiet:  rgba(10,132,255,.12);

  --green:       #30d158;
  --green-soft:  rgba(48,209,88,.18);
  --green-quiet: rgba(48,209,88,.10);

  --red:         #ff453a;
  --red-soft:    rgba(255,69,58,.18);
  --red-quiet:   rgba(255,69,58,.10);

  --orange:      #ff9f0a;
  --orange-soft: rgba(255,159,10,.18);
  --warn:        #ffd60a;
  --error:       #ff6961;
}

/* =========================================================================
   BASE
   ========================================================================= */
*{margin:0;padding:0;box-sizing:border-box;-webkit-tap-highlight-color:transparent}
html{font-size:16px}
body{
  font-family:var(--font);
  background:var(--window);
  color:var(--label);
  height:100vh;height:100dvh;
  overflow:hidden;
  -webkit-font-smoothing:antialiased;
  -moz-osx-font-smoothing:grayscale;
  text-rendering:optimizeLegibility;
  -webkit-text-size-adjust:100%;
  text-size-adjust:100%;
  letter-spacing:-.011em;
  overscroll-behavior:none;
  font-weight:400;
}
button,input,textarea,select{font-family:inherit;color:inherit}
input,textarea,select,button{letter-spacing:inherit}
::selection{background:var(--blue-soft);color:var(--label)}

::-webkit-scrollbar{width:10px;height:10px}
::-webkit-scrollbar-track{background:transparent}
::-webkit-scrollbar-thumb{background:transparent;border-radius:10px}
:hover::-webkit-scrollbar-thumb{background:var(--border)}
::-webkit-scrollbar-thumb:hover{background:var(--label-4)}

/* Performance guards. This app targets low-end hardware, so motion is
   deliberately cheap:
     - nothing paints a shadow, blur or filter (repaint cost scales with area)
     - no will-change, no translateZ/backface hacks, no forced layer promotion
     - transitions only touch colour, border, opacity and — on a single small
       element at a time — transform; never width/height/top/left, which relayout
     - durations stay at or under 180ms so the UI reads as instant, not animated
     - the 0s animation rule below stops every keyframe unless it opts back in
       with !important, which keeps stray library animations from ever running */
*,*::before,*::after{
  box-shadow:none !important;
  backdrop-filter:none !important;
  -webkit-backdrop-filter:none !important;
}
*{animation-duration:0s !important;animation-delay:0s !important}
button,.btn,.chip,.model-pill,.key-card,
.row,.bubble,.tinybtn,#pgSend,#pgStop,
.pg-icon-btn,.pg-empty-circle,.pg-msg-count,.pg-model-select-wrap,
.mini-copy,.mini-copy-front,.key-card-disabled,.more-item,.circle-btn,
.search-field input,.model-search-field input,.seg-thumb,
.pill,.metric-chip,.btn-row .btn,.ft-primary,.ft-more{
  transition:background-color .15s var(--ease-out), color .15s var(--ease-out), border-color .15s var(--ease-out), opacity .15s var(--ease-out);
}

/* Tab panes: the incoming pane fades in on its own. Nothing cross-fades, so
   only one subtree is ever compositing, and it is a plain opacity ramp with no
   layer hint attached. */
.pane-fade{transition:opacity .22s var(--ease-glide)}
.pane-fade.pane-in{opacity:0}

/* The toast and jump pill declare their own (equally cheap) transitions in
   their own blocks further down; nothing extra is needed here. */
.modal-backdrop{transition:opacity .16s var(--ease-out)}
.modal-backdrop.modal-in{opacity:0}

@keyframes spin{to{transform:rotate(360deg)}}
.btn .spinner{width:13px;height:13px;border:2.2px solid rgba(255,255,255,.4);border-top-color:#fff;border-radius:50%;animation:spin .6s linear infinite !important;display:inline-block}
.btn.secondary .spinner,.btn.ghost .spinner{border-color:var(--border-2);border-top-color:var(--label)}

/* =========================================================================
   APP LAYOUT
   ========================================================================= */
.app{display:flex;height:100vh;height:100dvh;position:relative}

.sidebar{
  width:256px;flex-shrink:0;
  background:var(--window-2);
  display:flex;flex-direction:column;
  border-right:1px solid var(--border);
  z-index:20;
}

.sidebar-hd{
  padding:max(14px,env(safe-area-inset-top)) 16px 8px;
  display:flex;align-items:center;justify-content:space-between;gap:8px;
}
.large-title{
  font-family:var(--font-display);
  font-size:1.4rem;font-weight:700;letter-spacing:-.022em;
  display:flex;align-items:center;gap:8px;line-height:1.15;
  color:var(--label);
}
.large-title svg{width:24px;height:24px;flex-shrink:0}

.sidebar-hd-btns{display:flex;gap:6px;align-items:center}
/* Forward arrow back INTO the open key. Only meaningful on the stacked
   layout while the key list is covering the detail pane. */
#openDetailBtn{display:none}

.circle-btn{
  width:30px;height:30px;border-radius:50%;
  background:transparent;border:none;color:var(--blue);
  cursor:pointer;display:flex;align-items:center;justify-content:center;
}
.circle-btn:hover{background:var(--blue-soft)}
.circle-btn:active{background:var(--blue-quiet)}
.circle-btn svg{width:18px;height:18px;stroke:currentColor;fill:none;stroke-width:2.2;stroke-linecap:round;stroke-linejoin:round}

.search-wrap{padding:4px 12px 10px}
.search-field{position:relative;display:flex;align-items:center}
.search-field svg{position:absolute;left:9px;width:13px;height:13px;stroke:var(--label-3);fill:none;stroke-width:2.2;pointer-events:none}
.search-field input{
  width:100%;background:var(--well);
  border:1px solid var(--border);
  outline:none;border-radius:8px;
  padding:6px 8px 6px 28px;
  font-size:.84rem;color:var(--label);font-weight:400;
}
body.dark .search-field input{background:var(--well);border-color:var(--border)}
.search-field input::placeholder{color:var(--label-3);font-weight:400}
.search-field input:focus{border-color:var(--blue)}

.key-list{flex:1;overflow-y:auto;padding:2px 10px 10px}

/* =========================================================================
   KEY CARDS
   The sidebar list — each row is a contained card. Apple uses these for
   Wallet passes, App Store listings, Reminders lists. Visible border +
   white surface = clearly "this is one thing".
   ========================================================================= */
.key-card{
  background:var(--panel);
  border:1px solid var(--border);
  border-radius:10px;
  padding:8px 11px;margin-bottom:6px;
  cursor:pointer;
  display:flex;flex-direction:column;gap:2px;
  position:relative;
  /* Performance: skip rendering off-screen cards. Oldest PCs get smooth scroll
     even with 200+ API keys. `contain-intrinsic-size` keeps scrollbar geometry
     correct so the bar doesn't shrink when cards virtualize in/out. */
  content-visibility:auto;
  contain-intrinsic-size:auto 76px;
}
.key-card:hover{background:var(--press);border-color:var(--border-2)}
.key-card.is-streaming{
  /* Subtle indicator that a chat is currently streaming on this key.
     Pure border change, no animation/GPU cost. */
  border-color:var(--orange);
  border-left-width:3px;
  padding-left:9px;
}
.key-card.is-disabled{opacity:.5;border-style:dashed}
.key-card.is-disabled:hover{opacity:.65}
.key-card.is-disabled .key-card-name{text-decoration:line-through;text-decoration-color:var(--label-3)}
.key-card.is-disabled.active{opacity:.6;border-color:var(--blue);border-style:solid}
.key-disable-btn{background:none;border:none;cursor:pointer;padding:2px;color:var(--label-3);display:inline-flex;align-items:center;flex-shrink:0;border-radius:4px}
.key-disable-btn:hover{background:var(--press);color:var(--label)}
.key-disable-btn svg{width:14px;height:14px;stroke:currentColor;fill:none;stroke-width:2;stroke-linecap:round;stroke-linejoin:round}
.key-card.is-disabled .key-disable-btn{color:var(--orange)}
.key-card.active{
  background:var(--blue-quiet);
  border-color:var(--blue);
  border-left-width:4px;
  padding-left:8px;
}
.key-card.active .key-card-name{font-weight:700;color:var(--blue)}

.key-card-header{display:flex;align-items:center;gap:6px;min-width:0}
.key-card-name{
  font-size:.88rem;font-weight:600;color:var(--label);
  white-space:nowrap;overflow:hidden;text-overflow:ellipsis;flex:1;
  letter-spacing:-.012em;
}
.key-card-url{
  font-size:.72rem;color:var(--label-3);
  white-space:nowrap;overflow:hidden;text-overflow:ellipsis;
  font-family:var(--mono);font-weight:400;
}
.key-card-meta{display:flex;justify-content:space-between;align-items:center;gap:6px;margin-top:2px;min-width:0}
.key-card-model{
  color:var(--label-2);
  font-size:.7rem;font-family:var(--mono);font-weight:400;
  max-width:100%;white-space:nowrap;overflow:hidden;text-overflow:ellipsis;line-height:1.4;
}
.key-card.active .key-card-model{color:var(--blue)}
.key-card-disabled{
  display:inline-flex;align-items:center;gap:4px;
  background:#ff9500;color:#fff;
  padding:2px 8px;border-radius:999px;
  font-size:.78rem;font-weight:700;letter-spacing:-.005em;
  flex-shrink:0;line-height:1.3;
  border:1px solid #ff9500;
}
body.dark .key-card-disabled{background:#ff9f0a;color:#1c1c1e;border-color:#ff9f0a}
.key-card-disabled-dot{width:5px;height:5px;border-radius:50%;background:#fff;flex-shrink:0}
body.dark .key-card-disabled-dot{background:#1c1c1e}

.status-dot{
  width:8px;height:8px;border-radius:50%; border:1px solid var(--border-2);
  background:var(--label-4);flex-shrink:0;display:inline-block;
}
.status-dot.ok{background:var(--green)}
.status-dot.err{background:var(--red)}
.status-dot.testing{background:var(--orange)}

/* =========================================================================
   SIDEBAR FOOTER
   ========================================================================= */
.sidebar-ft{
  display:flex;padding:10px 12px;
  padding-bottom:max(10px,env(safe-area-inset-bottom));
  border-top:1px solid var(--border);
  gap:8px;position:relative;background:var(--window-2);
}
.ft-primary{
  flex:1;height:34px;border-radius:9px;
  background:var(--blue);color:var(--blue-fg);border:1px solid var(--blue);
  font-size:.85rem;font-weight:600;cursor:pointer;
  display:flex;align-items:center;justify-content:center;gap:5px;
  letter-spacing:-.012em;
}
.ft-primary:hover{background:var(--blue-press);border-color:var(--blue-press)}
.ft-primary:active{transform:scale(.985)}
.ft-primary:disabled{opacity:.5;cursor:not-allowed}
.ft-primary svg{width:14px;height:14px;stroke:currentColor;fill:none;stroke-width:2.5;stroke-linecap:round;stroke-linejoin:round}

.ft-more{
  width:34px;height:34px;flex-shrink:0;
  display:flex;align-items:center;justify-content:center;
  background:var(--panel);border:1px solid var(--border);
  border-radius:9px;color:var(--label-2);cursor:pointer;
}
.ft-more:hover{background:var(--press);color:var(--label);border-color:var(--border-2)}
.ft-more:active{background:var(--press-2)}
.ft-more svg{width:18px;height:18px;stroke:currentColor;fill:none;stroke-width:2.4;stroke-linecap:round;stroke-linejoin:round}

.more-menu{
  position:absolute;bottom:54px;right:10px;
  width:220px;background:var(--panel-2);
  border:1px solid var(--border-2);border-radius:11px;
  z-index:25;display:none;flex-direction:column;padding:5px;
}
.more-menu.open{display:flex}
.more-item{
  display:flex;align-items:center;gap:10px;
  padding:7px 10px;font-size:.85rem;font-weight:500;
  color:var(--label);cursor:pointer;
  border-radius:6px;letter-spacing:-.012em;
}
.more-item:hover{background:var(--press)}
.more-item:active{background:var(--press-2)}
.more-item svg{width:16px;height:16px;stroke:currentColor;fill:none;stroke-width:2;stroke-linecap:round;stroke-linejoin:round;flex-shrink:0;color:var(--label-2)}
.more-sep{height:1px;background:var(--border);margin:4px 6px}
.more-item.danger{color:var(--red)}
.more-item.danger:hover{background:var(--red-soft)}
.more-item.danger svg{color:var(--red)}

/* =========================================================================
   DETAIL
   ========================================================================= */
.detail{
  flex:1;min-width:0;display:flex;flex-direction:column;
  background:var(--window);
  z-index:10;
}
.detail-topbar{
  height:50px;box-sizing:content-box;
  padding-top:env(safe-area-inset-top);
  border-bottom:1px solid var(--border);
  display:none;align-items:center;padding-left:8px;padding-right:8px;
  background:var(--window-2);
}
.back-btn{
  background:none;border:none;color:var(--blue);
  font-size:.95rem;font-weight:500;
  display:flex;align-items:center;gap:2px;cursor:pointer;padding:8px 6px;
  letter-spacing:-.012em;
}
.back-btn:hover{color:var(--blue-press)}
.back-btn svg{width:20px;height:20px;stroke:currentColor;fill:none;stroke-width:2.5;stroke-linecap:round;stroke-linejoin:round}

.detail-scroll{flex:1;overflow-y:auto;-webkit-overflow-scrolling:touch}
.detail-inner{max-width:680px;margin:0 auto;padding:28px 28px 60px;display:flex;flex-direction:column;gap:28px}

.detail-header{padding:0 4px 4px}
.detail-title-row{display:flex;align-items:center;gap:12px;flex-wrap:wrap}
.detail-title{
  font-family:var(--font-display);
  font-size:1.85rem;font-weight:700;letter-spacing:-.027em;line-height:1.15;
  color:var(--label);
}
.detail-sub{font-size:.88rem;color:var(--label-2);margin-top:6px;letter-spacing:-.008em;font-weight:400}

.pill{
  display:inline-flex;align-items:center;gap:5px;
  padding:3px 11px;border-radius:999px;
  font-size:.78rem;font-weight:600;letter-spacing:-.01em;
  border:1px solid transparent;
}
.pill .dot{width:6px;height:6px;border-radius:50%}
.pill.neutral{background:var(--well);color:var(--label-2);border-color:var(--border)}
.pill.neutral .dot{background:var(--label-3)}
.pill.ok{background:var(--green-quiet);color:var(--green);border-color:rgba(40,167,69,.2)}
.pill.ok .dot{background:var(--green)}
.pill.err{background:var(--red-quiet);color:var(--red);border-color:rgba(255,59,48,.2)}
.pill.err .dot{background:var(--red)}
.pill-disabled{
  background:#ff9500;color:#fff;border-color:#ff9500;
  padding:3px 11px;
}
body.dark .pill-disabled{
  background:#ff9f0a;color:#1c1c1e;border-color:#ff9f0a;
}
.pill-disabled .dot{background:#fff}
body.dark .pill-disabled .dot{background:#1c1c1e}

/* =========================================================================
   SEGMENTED CONTROL
   ========================================================================= */
.segmented{
  background:var(--well);
  padding:2px;border-radius:9px;
  display:flex;position:relative;
  border:1px solid var(--border);
}
.seg-thumb{
  position:absolute;top:2px;bottom:2px;left:0;
  background:var(--panel);
  border-radius:7px;
  border:1px solid var(--border-2);
  z-index:0;
  transition:transform .18s var(--ease-glide), width .18s var(--ease-glide);
}
.segmented button{
  flex:1;background:none;border:none;
  padding:6px 10px;font-size:.85rem;font-weight:500;
  color:var(--label-2);cursor:pointer;
  border-radius:7px;position:relative;z-index:1;
  letter-spacing:-.012em;white-space:nowrap;
}
.segmented button.active{color:var(--label);font-weight:600}
.segmented button:hover:not(.active){color:var(--label)}

/* =========================================================================
   GROUPS — "Apple with structure"
   The card has a real 1px border. Rows inside are separated by hairlines.
   This is the App Store / Wallet card look.
   ========================================================================= */
.group{display:flex;flex-direction:column;gap:4px}
/* Keep each section heading visually attached to its own box, not to the
   bottom of the box above it. */
#paneSetup>.group+.group,
#paneJsonc>.group+.group{margin-top:22px}
.group-title{
  font-size:.78rem;font-weight:600;color:var(--label-3);
  padding:0 6px 1px;
  letter-spacing:.01em;
}
.group-title b{color:var(--label-2);font-weight:600}
/* Details title: "DETAILS" label on the LEFT, 2 small icon-only copy
   buttons on the RIGHT. Quietly there, not shouting. Buttons are tiny
   icon-only pills — no text label cluttering the line. */
.group-title.details-title{
  display:flex;
  align-items:center;
  gap:6px;
  padding:0 6px 1px;
}
.group-title.details-title .dt-label{
  /* "Details" header on the LEFT, exactly as user asked. */
  color:var(--label-3);
  font-weight:600;
  letter-spacing:.01em;
  font-size:.78rem;
  flex-shrink:0;
}
.group-title.details-title .dt-actions{
  display:inline-flex;
  align-items:center;
  gap:4px;
  margin-left:auto;
  flex-shrink:0;
}
.group-title.details-title .dt-actions .mini-copy-front{
  /* Small icon-only button. Subtle, unobtrusive, but visible on hover. */
  padding:3px 5px;
  background:transparent;
  border:1px solid transparent;
  color:var(--label-3);
  border-radius:5px;
  display:inline-flex;
  align-items:center;
  justify-content:center;
  transition:background-color .15s var(--ease-out), color .15s var(--ease-out), border-color .15s var(--ease-out);
}
.group-title.details-title .dt-actions .mini-copy-front svg{width:12px;height:12px;stroke-width:2.2}
.group-title.details-title .dt-actions .mini-copy-front:hover{
  background:var(--press);
  color:var(--label);
  border-color:var(--border);
}
.group-title.details-title .dt-actions .mini-copy-front:active{background:var(--press-2)}
.group-card{
  background:var(--panel);
  border:1px solid var(--border);
  border-radius:12px;
  overflow:hidden;
}
body.dark .group-card{background:var(--panel);border-color:var(--border)}

.row{
  display:flex;align-items:center;gap:10px;
  padding:11px 14px;
  border-bottom:1px solid var(--border-soft);
}
.row:last-child{border-bottom:none}
.row-field{
  display:flex;align-items:center;
  padding:10px 14px;
  border-bottom:1px solid var(--border-soft);
}
.row-field label{
  width:72px;flex-shrink:0;
  font-size:.82rem;font-weight:500;
  color:var(--label-2);
  letter-spacing:-.012em;
}
.row-field input{
  flex:1;background:transparent;border:none;outline:none;
  font-size:.94rem;color:var(--label);
  padding:4px 0;font-weight:500;
  letter-spacing:-.012em;
}
.row-field input::placeholder{color:var(--label-3)}
.row-field .key-input-wrap{position:relative;display:flex;align-items:center;flex:1}
.row-field .key-input-wrap input{padding-right:28px;font-family:var(--mono);font-size:.85rem}
.eye-btn{
  position:absolute;right:0;background:none;border:none;
  color:var(--label-3);cursor:pointer;display:flex;padding:4px;
}
.eye-btn:hover{color:var(--label)}
.eye-btn svg{width:16px;height:16px;stroke:currentColor;fill:none;stroke-width:2.2;stroke-linecap:round;stroke-linejoin:round}

/* =========================================================================
   CHIPS — provider row
   ========================================================================= */
.chip-scroll-wrap{position:relative}
.chip-scroll{display:flex;gap:6px;flex-wrap:wrap;padding:10px 12px}
.chip{
  flex-shrink:0;background:var(--panel);
  border:1px solid var(--border);
  border-radius:999px;padding:5px 12px;
  font-size:.8rem;font-weight:500;color:var(--label-2);
  cursor:pointer;white-space:nowrap;
  letter-spacing:-.012em;
}
.chip:hover{background:var(--well);color:var(--label);border-color:var(--border-2)}
.chip.active{background:var(--blue);color:var(--blue-fg);border-color:var(--blue);font-weight:600}
.chip.active:hover{background:var(--blue-press);border-color:var(--blue-press)}

/* =========================================================================
   BUTTONS — four tiers, all with visible borders
   primary   = solid blue, white text
   secondary = white fill, gray border (Apple's "tinted" button)
   ghost     = transparent with border
   plain     = text-only
   ========================================================================= */
.btn{
  height:36px;border-radius:9px;
  font-size:.88rem;font-weight:500;cursor:pointer;
  display:inline-flex;align-items:center;justify-content:center;
  padding:0 14px;border:1px solid transparent;gap:6px;
  letter-spacing:-.012em;
  background:transparent;color:var(--label);
}
.btn:active{transform:scale(.985)}
.btn:focus-visible{outline:2px solid var(--blue);outline-offset:2px}
.btn:disabled{opacity:.45;cursor:not-allowed;pointer-events:none}
.btn.sm{height:30px;padding:0 12px;font-size:.78rem;border-radius:7px}

.btn.primary{background:var(--blue);color:var(--blue-fg);border-color:var(--blue);font-weight:600}
.btn.primary:hover{background:var(--blue-press);border-color:var(--blue-press)}
body.dark .btn.primary:hover{background:var(--blue-press);border-color:var(--blue-press)}
.btn.secondary{background:var(--panel);color:var(--label);border-color:var(--border)}
.btn.secondary:hover{background:var(--well);border-color:var(--border-2)}
.btn.ghost{background:transparent;color:var(--label);border-color:var(--border)}
.btn.ghost:hover{background:var(--press);border-color:var(--border-2)}
.btn.plain{background:transparent;color:var(--blue);border-color:transparent}
.btn.plain:hover{background:var(--blue-soft)}
.btn.danger{color:var(--red);border-color:transparent}
.btn.danger:hover{background:var(--red-soft);color:var(--red)}
.btn.danger.plain{color:var(--red)}
.btn.danger.plain:hover{background:var(--red-soft);color:var(--red)}

.btn-row{display:flex;gap:8px;flex-wrap:wrap;margin-top:14px}

/* =========================================================================
   BANNER / status
   ========================================================================= */
.banner{
  padding:10px 13px;border-radius:10px;
  font-size:.84rem;font-weight:500;line-height:1.5;
  margin-top:12px;display:none;
  white-space:pre-wrap;letter-spacing:-.005em;
  border:1px solid transparent;
}
.banner.show{display:block}
.banner.info{background:var(--well);color:var(--label);border-color:var(--border)}
.banner.ok{background:var(--green-quiet);color:var(--green);border-color:rgba(40,167,69,.25)}
.banner.err{background:var(--red-quiet);color:var(--error);border-color:rgba(255,59,48,.25)}

.metric-row{display:flex;gap:6px;flex-wrap:wrap;margin-top:10px}
.metric-chip{
  background:var(--panel);
  border:1px solid var(--border);
  border-radius:8px;padding:5px 10px;
  font-size:.76rem;color:var(--label-2);font-weight:500;
  letter-spacing:-.005em;
}
.metric-chip b{color:var(--label);margin-right:3px;font-weight:600}
.metric-chip span.good{color:var(--green)}
.metric-chip span.bad{color:var(--red)}

/* =========================================================================
   ENDPOINTS group
   ========================================================================= */
.ep-row{display:flex;align-items:center;gap:8px}
.ep-label{font-size:.74rem;font-weight:500;color:var(--label-3);width:50px;flex-shrink:0;letter-spacing:-.005em}
.ep-val{font-family:var(--mono);font-size:.78rem;color:var(--label-2);overflow:hidden;text-overflow:ellipsis;white-space:nowrap;flex:1;font-weight:400}
.mini-copy{background:none;border:1px solid transparent;color:var(--label-3);cursor:pointer;display:flex;padding:5px;border-radius:5px;flex-shrink:0}
.mini-copy:hover{background:var(--press);color:var(--label);border-color:var(--border)}
.mini-copy:active{background:var(--press-2)}
.mini-copy svg{width:13px;height:13px;stroke:currentColor;fill:none;stroke-width:2.2;stroke-linecap:round;stroke-linejoin:round}
.mini-copy-front{background:var(--panel);border:1px solid var(--border);color:var(--label-2);padding:4px 7px;gap:4px;align-items:center;display:inline-flex;border-radius:6px}
.mini-copy-front:hover{background:var(--blue-quiet);border-color:var(--blue);color:var(--blue)}
.mini-copy-front:active{background:var(--blue-soft)}

/* =========================================================================
   MODELS (in setup)
   ========================================================================= */
.model-search{padding:10px 10px 4px}
.model-search-field{position:relative;display:flex;align-items:center}
.model-search-field svg{position:absolute;left:9px;width:13px;height:13px;stroke:var(--label-3);fill:none;stroke-width:2}
.model-search-field input{
  width:100%;background:var(--panel);
  border:1px solid var(--border);outline:none;
  border-radius:8px;padding:6px 10px 6px 28px;
  font-size:.82rem;color:var(--label);font-weight:400;font-family:inherit;
}
.model-search-field input:focus{border-color:var(--blue)}
.model-count-badge{position:absolute;right:10px;font-size:.74rem;color:var(--label-3);pointer-events:none}

.model-scroll{max-height:300px;overflow-y:auto;padding:6px 10px 10px}
.model-grid{display:grid;grid-template-columns:repeat(auto-fill,minmax(180px,1fr));gap:6px;padding:2px 0}
.model-pill{
  background:var(--panel);
  border:1px solid var(--border);
  border-radius:999px;padding:4px 8px;
  display:flex;align-items:center;gap:2px;cursor:pointer;
  min-width:0;user-select:none;
  letter-spacing:-.012em;
}
.model-pill:hover{background:var(--well);border-color:var(--border-2)}
.model-pill.on{background:var(--green-quiet);border-color:var(--green)}
.model-pill.on:hover{background:var(--green-soft)}
.model-pill.off{opacity:.55}
.model-pill.off:hover{opacity:.85}
.model-pill-name{
  font-family:var(--mono);font-size:.76rem;color:inherit;
  overflow:hidden;text-overflow:ellipsis;white-space:nowrap;
  flex:1;padding:0 4px;font-weight:inherit;
}
.model-pill-copy{
  background:transparent;border:none;color:var(--label-3);
  cursor:pointer;padding:3px;border-radius:4px;
  display:flex;align-items:center;justify-content:center;flex-shrink:0;
}
.model-pill-copy:hover{background:var(--press-2);color:var(--label)}
.model-pill-copy svg{width:11px;height:11px;stroke:currentColor;fill:none;stroke-width:2.2}

.tinybtn{background:var(--panel);border:1px solid var(--border);color:var(--label);font-size:.72rem;padding:4px 9px;border-radius:6px;cursor:pointer;font-weight:500;letter-spacing:-.005em}
.tinybtn:hover{background:var(--well);border-color:var(--border-2)}
.tinybtn.icon-only{
  width:32px;height:32px;padding:0;
  display:inline-flex;align-items:center;justify-content:center;
  flex-shrink:0;border-radius:8px;
}
.tinybtn.icon-only svg{width:16px;height:16px;fill:none;stroke:currentColor;stroke-width:2;stroke-linecap:round;stroke-linejoin:round}

.placeholder-row{padding:22px 14px;text-align:center;color:var(--label-3);font-size:.85rem;line-height:1.5}

/* =========================================================================
   EMPTY STATE
   ========================================================================= */
.empty-detail{
  flex:1;display:flex;flex-direction:column;
  align-items:center;justify-content:center;text-align:center;
  padding:30px;color:var(--label-3);
}
.empty-detail .icon-wrap{
  width:84px;height:84px;border-radius:22px;
  background:var(--blue-soft);
  border:1px solid rgba(0,122,255,.2);
  display:flex;align-items:center;justify-content:center;margin-bottom:20px;
}
.empty-detail .icon-wrap svg{width:40px;height:40px;stroke:var(--blue);fill:none;stroke-width:1.7;stroke-linecap:round;stroke-linejoin:round}
.empty-detail h2{
  font-family:var(--font-display);
  font-size:1.5rem;font-weight:700;color:var(--label);
  margin-bottom:8px;letter-spacing:-.025em;
}
.empty-detail p{font-size:.94rem;line-height:1.5;max-width:340px;margin-bottom:22px;color:var(--label-2)}

.empty-list{color:var(--label-3);font-size:.88rem;padding:30px 16px;text-align:center;line-height:1.6}
.empty-list b{color:var(--label-2)}

/* =========================================================================
   PLAYGROUND (chat) — polished, balanced
   ========================================================================= */
.pg-wrap{
  display:flex;flex-direction:column;
  position:relative; /* anchor for the jump pill */
  height:calc(100vh - 220px);height:calc(100dvh - 220px);min-height:300px;
  background:var(--window);
  border:1px solid var(--border);
  border-radius:14px;
  overflow:hidden;
  margin:0 -4px;
}
.pg-topbar{
  display:flex;align-items:center;justify-content:space-between;gap:10px;
  padding:9px 12px;
  background:var(--panel);
  border-bottom:1px solid var(--border);
  min-height:48px;
  flex-shrink:0;
}
.pg-topbar-left{display:flex;align-items:center;gap:8px;min-width:0;flex:1;overflow:hidden}
.pg-topbar-right{display:flex;align-items:center;gap:6px;flex-shrink:0}
.pg-model-select-wrap{
  display:flex;align-items:center;gap:8px;
  background:var(--well);padding:4px 6px 4px 12px;border-radius:9px;
  border:1px solid var(--border);
  min-width:0;max-width:100%;flex:1;
  transition:border-color .15s var(--ease-out);
}
.pg-model-select-wrap:hover{border-color:var(--border-2)}
.pg-model-select-wrap .pg-model-label{
  font-size:.78rem;font-weight:600;color:var(--label-3);
  letter-spacing:.01em;flex-shrink:0;
}
.pg-model-select-wrap select{
  background:transparent;border:none;
  font-size:.84rem;font-weight:500;color:var(--label);
  outline:none;cursor:pointer;
  padding:4px 6px;
  min-width:0;flex:1;
  text-overflow:ellipsis;font-family:var(--mono);
  letter-spacing:-.005em;
}
.pg-msg-count{
  font-size:.72rem;color:var(--label-3);font-weight:500;
  padding:0 6px;letter-spacing:-.005em;white-space:nowrap;
  display:inline-flex;align-items:center;gap:5px;
}
.pg-msg-count .dot{width:4px;height:4px;border-radius:50%;background:var(--label-4)}
.pg-icon-btn{
  width:30px;height:30px;border-radius:8px;
  background:transparent;border:1px solid transparent;
  color:var(--label-3);cursor:pointer;flex-shrink:0;
  display:inline-flex;align-items:center;justify-content:center;
}
.pg-icon-btn:hover{background:var(--press);color:var(--label);border-color:var(--border)}
.pg-icon-btn:active{background:var(--press-2)}
.pg-icon-btn svg{width:15px;height:15px;stroke:currentColor;fill:none;stroke-width:2;stroke-linecap:round;stroke-linejoin:round}

.pg-empty{
  flex:1;display:flex;flex-direction:column;align-items:center;justify-content:center;
  text-align:center;color:var(--label-3);padding:36px 30px;
  gap:12px;line-height:1.55;
}
.pg-empty-circle{
  width:64px;height:64px;border-radius:18px;
  display:flex;align-items:center;justify-content:center;
  font-size:1.7rem;font-weight:600;flex-shrink:0;
  border:1px solid var(--border);
}
.pg-empty-title{
  font-family:var(--font-display);font-size:1.25rem;font-weight:700;
  color:var(--label);letter-spacing:-.024em;line-height:1.2;
  margin-top:4px;
}
.pg-empty-sub{
  font-size:.88rem;color:var(--label-2);max-width:400px;line-height:1.55;
}
.pg-empty-sub b{color:var(--label);font-weight:600}
.pg-empty-sub kbd{
  background:var(--well);border:1px solid var(--border);
  border-radius:4px;padding:1px 5px;font-family:var(--mono);
  font-size:.72rem;color:var(--label-3);font-weight:500;
}
.pg-sugg-row{
  display:flex;flex-wrap:wrap;gap:8px;justify-content:center;
  max-width:560px;margin-top:8px;
}
.pg-sugg{
  background:var(--panel);border:1px solid var(--border);
  border-radius:11px;padding:9px 14px;
  font-size:.8rem;font-weight:500;color:var(--label-2);
  cursor:pointer;font-family:inherit;letter-spacing:-.005em;
  transition:background-color .15s var(--ease-out), border-color .15s var(--ease-out), color .15s var(--ease-out), transform .15s var(--ease-out);
  display:inline-flex;align-items:center;gap:6px;
  line-height:1.2;
}
.pg-sugg:hover{background:var(--blue-quiet);border-color:var(--blue);color:var(--blue)}
.pg-sugg:active{transform:scale(.98)}
.pg-more{display:block;width:100%;margin:0 0 10px;padding:9px 12px;border:1px solid var(--sep);
  border-radius:10px;background:var(--well);color:var(--label-2);font:inherit;font-size:.8rem;
  cursor:pointer;transition:background-color .15s var(--ease-out), color .15s var(--ease-out)}
.pg-more:hover{background:var(--card);color:var(--label-1)}

.pg-log{
  flex:1;overflow-y:auto;
  background:transparent;
  padding:18px 0;
  display:flex;flex-direction:column;
  min-height:0;
  scroll-behavior:auto; /* don't smooth-scroll: it fights users on old PCs */
}
/* "↓ N new" pill shown when user scrolled up and new messages arrived */
.pg-jump-pill{
  position:absolute;
  left:50%;bottom:80px;
  transform:translateX(-50%) translateY(6px);
  background:var(--blue);color:#fff;
  padding:7px 14px;border-radius:999px;
  font-size:.78rem;font-weight:600;
  box-shadow:none; /* no GPU cost */
  cursor:pointer;
  opacity:0;pointer-events:none;
  transition:opacity .18s var(--ease-out), transform .18s var(--ease-glide);
  z-index:5;
  border:1px solid var(--blue-press);
  user-select:none;
  display:inline-flex;align-items:center;gap:5px;
}
.pg-jump-pill.show{opacity:1;transform:translateX(-50%) translateY(0);pointer-events:auto}
.pg-jump-pill:hover{background:var(--blue-press)}
.bubble-row{
  display:flex;padding:0 18px;
  margin:6px 0;gap:12px;align-items:flex-start;
  animation:bubble-in .22s cubic-bezier(.25,.46,.45,.94) !important;
  animation-duration:.22s !important;
}
.bubble-row.user{justify-content:flex-end}
.bubble-row.bot{justify-content:flex-start}
@keyframes bubble-in{
  from{opacity:0;transform:translateY(4px)}
  to{opacity:1;transform:translateY(0)}
}

.chat-avatar{
  width:30px;height:30px;border-radius:50%;
  background:var(--panel);
  border:1px solid var(--border);
  display:flex;align-items:center;justify-content:center;
  color:var(--label-2);
  flex-shrink:0;user-select:none;overflow:hidden;
  font-size:.7rem;font-weight:700;letter-spacing:-.01em;
}
.chat-avatar svg{width:16px;height:16px;stroke:currentColor;fill:none;stroke-width:2.2;stroke-linecap:round;stroke-linejoin:round}
.bubble-row.user .chat-avatar{
  background:var(--blue);color:#fff;border-color:var(--blue);
  font-weight:700;
}
.bubble-row.bot .chat-avatar{
  background:linear-gradient(135deg,#7c5cff,#0095ff);
  color:#fff;border-color:transparent;
  font-weight:700;
}
.bubble-wrap{display:flex;flex-direction:column;max-width:78%;min-width:0;flex:0 1 auto}
.bubble-row.user .bubble-wrap{order:1;align-items:flex-end}
.bubble-row.bot .bubble-wrap{order:2;align-items:flex-start}

.bubble-header{
  display:flex;align-items:center;gap:6px;
  font-size:.7rem;color:var(--label-3);font-weight:500;
  margin:0 2px 4px;letter-spacing:-.005em;
  flex-wrap:wrap;
}
.bubble-sender{font-weight:600;color:var(--label-2)}
/* "Live" streaming indicator sits inside .bubble-time */
.bubble-time{color:var(--label-3);font-size:.68rem;position:relative;display:inline-flex;align-items:center;gap:5px}
.bubble-model{
  color:var(--label-3);font-size:.66rem;
  font-family:var(--mono);background:var(--well);
  padding:1px 6px;border-radius:4px;border:1px solid var(--border-soft);
  font-weight:500;
}
.bubble-row.user .bubble-header{justify-content:flex-end}

/* Typing row: shows the "thinking" indicator while a stream is starting. */
.bubble-row.typing-row .bubble{background:var(--well);border-color:var(--border)}

.bubble{
  max-width:100%;padding:10px 14px;
  border-radius:19px;font-size:.94rem;line-height:1.5;
  overflow-wrap:anywhere;
  letter-spacing:-.012em;font-weight:400;
  border:1px solid transparent;
  position:relative;
}
.bubble-row.user .bubble{
  background:var(--blue);color:#fff;border-color:var(--blue);
  border-bottom-right-radius:6px;
  box-shadow:none;
}
.bubble-row.bot .bubble{
  background:var(--panel);color:var(--label);border-color:var(--border);
  border-bottom-left-radius:6px;
}
body.dark .bubble-row.bot .bubble{background:var(--window-2);border-color:var(--border)}
/* ---- chat polish ------------------------------------------------------
   Readability tweaks only: nothing here changes how messages are built,
   sent, streamed or stored. */
/* 1. Bubbles were full-width on wide screens, which makes long replies hard
      to read. Cap them like every good chat app does. */
.bubble{max-width:min(78ch,86%)}
/* 2. Consecutive messages from the same side belong together: tighten the
      gap and square off the inner corner so they read as one group. */
.bubble-row + .bubble-row.user{margin-top:2px}
.bubble-row + .bubble-row.bot{margin-top:2px}
.bubble-row.user + .bubble-row.user .bubble{border-bottom-right-radius:19px;border-top-right-radius:6px}
.bubble-row.bot  + .bubble-row.bot  .bubble{border-bottom-left-radius:19px;border-top-left-radius:6px}
/* 3. A little more breathing room between turns and at the edges. */
.pg-log{padding:22px 0 10px;scroll-padding-bottom:16px}
.bubble-row{padding:0 20px}
/* 4. Links inside replies should be obvious against both bubble colours. */
.bubble-row.bot .bubble a{color:var(--blue);text-decoration:underline;text-underline-offset:2px}
.bubble-row.user .bubble a{color:#fff;text-decoration:underline;text-underline-offset:2px}
/* 5. Code inside a reply reads better with a touch more contrast/room. */
.bubble-row.bot .bubble pre{border-radius:10px;padding:10px 12px;margin:8px 0}
.bubble-row.bot .bubble :not(pre)>code{padding:1px 5px;border-radius:5px;font-size:.86em}
/* 6. The copy button under a reply should stay out of the way until hover,
      then be clearly clickable. Keyboard focus still reveals it. */
.bubble-copy{opacity:0;transition:opacity .13s var(--ease-out),color .13s var(--ease-out)}
.bubble-row:hover .bubble-copy,.bubble-copy:focus-visible{opacity:1}
@media (hover:none){.bubble-copy{opacity:1}}
/* 7. Composer: a slightly taller comfortable typing area on big screens. */
.pg-composer textarea{max-height:180px}

.bubble-row.bot .bubble.error{background:var(--red-quiet);color:var(--error);border-color:rgba(255,59,48,.3)}

.bubble-copy{
  margin-top:3px;height:22px;padding:0 8px;
  display:inline-flex;align-items:center;gap:4px;
  border:1px solid transparent;
  background:transparent;color:var(--label-3);
  border-radius:6px;cursor:pointer;opacity:0;
}
.bubble-copy svg{width:13px;height:13px;fill:none;stroke:currentColor;stroke-width:2;stroke-linecap:round;stroke-linejoin:round}
.bubble-copy:hover{background:var(--press);color:var(--label);border-color:var(--border)}
.bubble-row:hover .bubble-copy,.bubble-copy:focus-visible{opacity:1}
.bubble-actions{
  display:inline-flex;align-items:center;gap:2px;
  margin-top:3px;
  opacity:0;
  transition:opacity .12s ease;
}
.bubble-row:hover .bubble-actions,.bubble-actions:focus-within{opacity:1}
.bubble-action{
  height:22px;padding:0 7px;
  display:inline-flex;align-items:center;gap:3px;
  border:1px solid transparent;
  background:transparent;color:var(--label-3);
  border-radius:6px;cursor:pointer;
  font-size:.72rem;font-weight:500;
  font-family:inherit;letter-spacing:-.003em;
}
.bubble-action svg{width:12px;height:12px;fill:none;stroke:currentColor;stroke-width:2;stroke-linecap:round;stroke-linejoin:round}
.bubble-action:hover{background:var(--press);color:var(--label);border-color:var(--border)}
@media (hover:none){
  .bubble-copy{opacity:.55}
  .mini-copy{padding:8px}
  .model-pill-copy{padding:7px}
}

.typing-dots{
  display:flex;gap:4px;padding:8px 12px;align-items:center;
}
.typing-dots span{
  width:7px;height:7px;background:var(--label-3);border-radius:50%;
  animation:pulse 1.1s ease-in-out infinite !important;
}
/* The global "*{animation-delay:0s !important}" reset above outranks a plain
   declaration here regardless of specificity, so these need !important too. */
.typing-dots span:nth-child(2){animation-delay:.15s !important}
.typing-dots span:nth-child(3){animation-delay:.3s !important}
@keyframes pulse{0%,100%{opacity:.3;transform:scale(.85)}50%{opacity:1;transform:scale(1)}}

.pg-composer-wrap{
  padding:12px 14px 14px;
  border-top:1px solid var(--border);
  background:var(--panel);
  flex-shrink:0;
}
.pg-composer-meta{
  display:flex;align-items:center;justify-content:space-between;
  margin-top:7px;padding:0 4px;
  font-size:.7rem;color:var(--label-3);
  letter-spacing:-.005em;
}
.pg-input-count{font-family:var(--mono);color:var(--label-2);font-weight:500}
.pg-hint{color:var(--label-3)}
.pg-hint kbd{
  background:var(--well);border:1px solid var(--border);
  border-radius:4px;padding:1px 4px;font-family:var(--mono);
  font-size:.66rem;color:var(--label-2);font-weight:500;
  margin:0 1px;
}
.pg-stream-banner{
  display:none;
  align-items:center;gap:6px;
  margin:0 0 8px;
  padding:7px 12px;
  background:var(--orange-soft);
  border:1px solid rgba(255,149,0,.25);
  border-radius:10px;
  font-size:.78rem;font-weight:500;color:var(--warn);
}
.pg-stream-banner.show{display:flex}
.pg-stream-banner .dot{width:6px;height:6px;border-radius:50%;background:var(--orange);flex-shrink:0;animation:pulse 1.1s ease-in-out infinite !important}
.pg-stream-banner button{background:transparent;border:1px solid var(--orange);color:var(--warn);border-radius:6px;padding:3px 10px;font-size:.72rem;cursor:pointer;margin-left:auto;font-weight:600;letter-spacing:-.005em}
.pg-stream-banner button:hover{background:var(--orange);color:#fff}
.pg-composer{
  display:flex;align-items:flex-end;gap:8px;
  background:var(--well);
  border:1px solid var(--border);
  border-radius:16px;
  padding:6px 8px 6px 16px;
  transition:border-color .15s var(--ease-out), background-color .15s var(--ease-out);
}
.pg-composer:hover{border-color:var(--border-2)}
.pg-composer:focus-within{background:var(--panel);border-color:var(--blue)}
.pg-composer.is-streaming{border-color:var(--orange);background:var(--orange-soft)}
.pg-composer textarea{
  flex:1;background:none;border:none;outline:none;
  font-size:.95rem;color:var(--label);
  resize:none;max-height:140px;min-height:24px;
  padding:8px 0;line-height:1.5;
  letter-spacing:-.012em;
  font-family:inherit;font-weight:400;
}
.pg-composer textarea::placeholder{color:var(--label-3)}
.pg-composer button{
  width:34px;height:34px;border-radius:50%;
  border:none;cursor:pointer;
  display:flex;align-items:center;justify-content:center;
  flex-shrink:0;
}
.pg-composer button:active{transform:scale(.92)}

/* =========================================================================
   TOAST
   ========================================================================= */
.toast{
  position:fixed;bottom:24px;left:50%;
  transform:translateX(-50%) translateY(20px);
  background:rgba(20,20,24,.95);color:#fff;
  padding:9px 18px;border-radius:999px;
  font-size:.85rem;font-weight:500;
  z-index:100;opacity:0;pointer-events:none;
  letter-spacing:-.012em;
  max-width:88vw;text-align:center;
  border:1px solid rgba(255,255,255,.08);
  /* Small fixed element: opacity + a short translate, same budget as the
     jump pill. This transition was lost in an earlier refactor. */
  transition:opacity .2s var(--ease-out), transform .2s var(--ease-glide);
}
body.dark .toast{background:rgba(235,235,245,.95);color:#000;border-color:rgba(0,0,0,.08)}
.toast.show{opacity:1;transform:translateX(-50%) translateY(0)}



/* =========================================================================
   JSONC TAB
   ========================================================================= */
.jtabs{display:flex;gap:0;padding:4px 6px 0;border-bottom:1px solid var(--border-soft);background:var(--well);align-items:center;flex-wrap:nowrap;overflow-x:auto}
.jtab{background:transparent;border:none;padding:7px 12px;font-size:.82rem;font-weight:500;color:var(--label-2);cursor:pointer;border-bottom:2px solid transparent;letter-spacing:-.012em;flex-shrink:0;white-space:nowrap}
.jtab.active{color:var(--blue);border-bottom-color:var(--blue);font-weight:500}
.jstat{font-size:.74rem;font-weight:500;padding:6px 10px;flex-shrink:0;white-space:nowrap;overflow:hidden;text-overflow:ellipsis;max-width:60%}
.jstat.ok{color:var(--green)}
.jstat.err{color:var(--red)}
.jstat code{background:var(--panel);padding:1px 5px;border-radius:4px;font-family:var(--mono);font-size:.7rem;color:var(--label-2);font-weight:500;border:1px solid var(--border)}
/* Small copy icon that lives at the top-right of the config tab strip and
   copies whichever tab ("This key" / "All keys") is currently active. */
.jcopy{
  flex-shrink:0;margin:0 6px 0 2px;width:26px;height:26px;
  display:flex;align-items:center;justify-content:center;
  background:transparent;border:1px solid transparent;border-radius:7px;
  color:var(--label-3);cursor:pointer;transition:background-color .13s var(--ease-out),color .13s var(--ease-out);
}
.jcopy:hover{background:var(--panel);color:var(--label);border-color:var(--border)}
.jcopy:active{background:var(--well)}
.jcopy.copied{color:var(--green)}
.jcopy svg{width:14px;height:14px}
/* Scrollbar on the LEFT for the two config code panes only. Flipping the
   element and its child restores normal text direction while moving the
   scrollbar to the other edge. */
.jcode>code{display:inline-block;min-width:100%;font:inherit;color:inherit;background:none;padding:0;border:none;white-space:pre}
.jcode{
  font-family:var(--mono);font-size:.76rem;line-height:1.55;
  padding:14px;margin:0;
  max-height:520px;overflow:auto;
  background:var(--panel);color:var(--label);
  white-space:pre;font-weight:400;
}

/* =========================================================================
   MODAL
   ========================================================================= */
.modal-backdrop{
  position:fixed;inset:0;
  background:rgba(0,0,0,.4);
  z-index:100;
  display:flex;align-items:center;justify-content:center;padding:16px;
}
body.dark .modal-backdrop{background:rgba(0,0,0,.55)}
.modal{
  background:var(--panel-2);
  border:1px solid var(--border-2);
  border-radius:14px;
  width:100%;max-width:560px;max-height:80vh;
  display:flex;flex-direction:column;
}
.modal-hd{
  padding:14px 16px;display:flex;
  justify-content:space-between;align-items:flex-start;gap:12px;
  border-bottom:1px solid var(--border);
}
.modal-hd b{font-size:.95rem;font-weight:600;letter-spacing:-.012em}
.modal-body{padding:6px 0;overflow-y:auto;flex:1}
.modal-ft{padding:10px 12px;display:flex;justify-content:flex-end;gap:8px;border-top:1px solid var(--border)}

.imp-list{display:flex;flex-direction:column}
.imp-row{
  display:flex;align-items:center;gap:10px;
  padding:10px 16px;cursor:pointer;
  border-bottom:1px solid var(--border-soft);
}
.imp-row:last-child{border-bottom:none}
.imp-row:hover{background:var(--press)}
.imp-row input[type=checkbox]{width:16px;height:16px;accent-color:var(--blue);cursor:pointer}
.imp-badge{
  font-size:.62rem;padding:2px 7px;border-radius:4px;
  font-weight:700;letter-spacing:.04em;flex-shrink:0;
  border:1px solid transparent;
}
.imp-badge.add{background:var(--green-quiet);color:var(--green);border-color:rgba(40,167,69,.25)}
.imp-badge.update{background:var(--orange-soft);color:var(--orange);border-color:rgba(255,149,0,.3)}
.imp-main{flex:1;min-width:0}
.imp-name{font-size:.88rem;font-weight:600;letter-spacing:-.012em}
.imp-url{font-size:.72rem;color:var(--label-3);font-family:var(--mono);white-space:nowrap;overflow:hidden;text-overflow:ellipsis}
.imp-meta{font-size:.72rem;color:var(--label-3);flex-shrink:0}

/* =========================================================================
   MOBILE
   ========================================================================= */
@media (max-width:1100px){
  .sidebar{position:fixed;inset:0;width:100%;transition:transform .28s var(--ease-glide);z-index:20}
  .detail{position:fixed;inset:0;transform:translateX(100%);transition:transform .28s var(--ease-glide);z-index:21}
  .app.show-detail .sidebar{transform:translateX(-28%)}
  .app.show-detail .detail{transform:translateX(0)}
  .app.has-open-key:not(.show-detail) #openDetailBtn{display:flex}
  .detail-topbar{display:flex;position:sticky;top:0;z-index:30;background:var(--window-2);backdrop-filter:saturate(180%) blur(12px);-webkit-backdrop-filter:saturate(180%) blur(12px)}
  /* .detail is the scroll container; the bar sticks to its top edge. */
  .detail{overflow-y:auto;-webkit-overflow-scrolling:touch}
  .detail-inner{padding:16px 16px 50px;gap:22px}
  .large-title{font-size:1.7rem}
  .detail-title{font-size:1.55rem}
}
@media (max-width:480px){
  .detail-inner{padding:12px 14px 60px;gap:18px}
  input,textarea,select,.pg-composer textarea{font-size:16px}
  .btn-row{display:grid;grid-template-columns:1fr 1fr;gap:8px}
  .btn-row .btn:first-child{grid-column:span 2;height:40px}
  .btn{font-size:.84rem;padding:0 10px}
  .model-grid{grid-template-columns:repeat(auto-fill,minmax(140px,1fr));gap:6px}
}
@media (max-width:380px){
  .detail-inner{padding:10px 10px 60px}
  .model-grid{grid-template-columns:1fr}
  .btn-row{grid-template-columns:1fr}
  .btn-row .btn:first-child{grid-column:auto}
  .pg-model-select-wrap{margin-right:0}
  .pg-model-select-wrap select{max-width:60vw}
  .large-title{font-size:1.5rem}
  .metric-row{gap:6px}
}

/* Theme cross-fade: colour-only, active ONLY while .theme-anim is on <body>
   (toggleTheme adds it for one beat, then removes it). No transform, no layer
   promotion, no filters — it's the same repaint the instant switch already
   does, just eased. Wrapped in no-preference so reduced-motion stays instant. */
@media (prefers-reduced-motion:no-preference){
  body.theme-anim,
  body.theme-anim *,
  body.theme-anim *::before,
  body.theme-anim *::after{
    transition:background-color .22s var(--ease-out), color .22s var(--ease-out), border-color .22s var(--ease-out) !important;
  }
}

@media (prefers-reduced-motion:reduce){
  *,*::before,*::after{
    animation-duration:.001ms !important;
    animation-iteration-count:1 !important;
    transition-duration:.001ms !important;
    scroll-behavior:auto !important;
  }
  .btn .spinner,.pg-stream-banner .dot{
    animation-duration:.001ms !important;
    animation-iteration-count:1 !important;
  }
}

/* Drag and drop reordering */
.key-list.dragging { cursor: grabbing !important; user-select: none; -webkit-user-select: none; }
.key-list.dragging .key-card { opacity: 0.4 !important; pointer-events: none; transition: opacity 0.15s ease; }
.key-list.dragging .key-card.drag-source { opacity: 1 !important; pointer-events: auto; background: var(--well) !important; border-left:3px solid var(--blue); transition: opacity 0.15s ease; cursor: grabbing !important; }
.drop-indicator { height: 3px; margin: 2px 0; border-radius: 2px; background: var(--blue); opacity: 0.95; pointer-events: none; }
.key-card:hover .drag-grip { opacity: 0.8 !important; }

/* Search clear button */
.key-count-badge{position:absolute;right:12px;font-size:.74rem;color:var(--label-3);pointer-events:none;font-weight:400;white-space:nowrap;transition:opacity .12s ease}
.key-count-badge.hide{opacity:0}
.search-clear {
  position: absolute;
  right: 10px;
  width: 18px;
  height: 18px;
  border-radius: 50%;
  background: var(--label-4);
  color: #fff;
  border: none;
  display: flex;
  align-items: center;
  justify-content: center;
  font-size: 13px;
  font-weight: 700;
  line-height: 1;
  cursor: pointer;
  opacity: 0;
  pointer-events: none;
  transition: opacity 0.15s var(--ease-out), background-color 0.15s var(--ease-out);
  padding: 0;
  z-index: 5;
}
.search-clear.show { opacity: 1; pointer-events: auto; }
.search-clear:hover { background: var(--label-3); }


/* =========================================================================
   PLAYGROUND MARKDOWN + RTL
   ========================================================================= */
.setup-actions-bottom{margin-top:18px}
.bubble.md-rendered{overflow:auto}
.bubble.md-rendered > :first-child{margin-top:0}
.bubble.md-rendered > :last-child{margin-bottom:0}
.bubble.md-rendered p,
.bubble.md-rendered ul,
.bubble.md-rendered ol,
.bubble.md-rendered blockquote,
.bubble.md-rendered pre,
.bubble.md-rendered table,
.bubble.md-rendered hr{margin:.58em 0}
.bubble.md-rendered ul,
.bubble.md-rendered ol{padding-inline-start:1.25em}
.bubble.md-rendered li+li{margin-top:.22em}
.bubble.md-rendered a{color:inherit;text-decoration:underline;text-underline-offset:2px;text-decoration-thickness:1px}
.bubble.md-rendered pre{
  background:var(--well);
  border:1px solid var(--border);
  border-radius:10px;
  padding:10px 12px;
  overflow:auto;
  direction:ltr;
  text-align:left;
  white-space:pre;
  line-height:1.5;
  position:relative;
}
/* Copy button overlay on code blocks */
.bubble.md-rendered pre .code-copy{
  position:absolute;
  top:6px;right:6px;
  background:var(--panel);
  border:1px solid var(--border);
  color:var(--label-3);
  padding:3px 7px;
  font-size:.68rem;font-weight:500;
  border-radius:5px;
  cursor:pointer;
  display:inline-flex;align-items:center;gap:3px;
  opacity:0;
  font-family:var(--font);
  line-height:1;
}
.bubble.md-rendered pre:hover .code-copy{opacity:1}
.bubble.md-rendered pre .code-copy:hover{background:var(--blue-quiet);color:var(--blue);border-color:var(--blue)}
.bubble.md-rendered pre .code-copy.copied{background:var(--green-quiet);color:var(--green);border-color:rgba(40,167,69,.3);opacity:1}
.bubble.md-rendered pre .code-copy svg{width:11px;height:11px}
.bubble.md-rendered code,
.bubble.md-rendered kbd,
.bubble.md-rendered samp,
.bubble.md-rendered var{font-family:var(--mono);direction:ltr;unicode-bidi:isolate}
.bubble.md-rendered :not(pre)>code{
  background:var(--well);
  border:1px solid var(--border-soft);
  border-radius:5px;
  padding:1px 5px;
  font-size:.84em;
}
.bubble.md-rendered blockquote{
  border-inline-start:3px solid var(--blue);
  padding-inline-start:12px;
  color:var(--label-2);
}
.bubble.md-rendered table{
  width:100%;
  border-collapse:collapse;
  display:block;
  overflow:auto;
}
.bubble.md-rendered th,
.bubble.md-rendered td{
  border:1px solid var(--border);
  padding:6px 8px;
  text-align:start;
  vertical-align:top;
}
.bubble.md-rendered mark{background:var(--orange-soft);color:inherit;padding:0 .18em;border-radius:4px}
.bubble.md-rendered .task-item{list-style:none;margin-inline-start:0}
.bubble.md-rendered .task-item input{margin-inline-end:8px}
.bubble.md-rendered h1,
.bubble.md-rendered h2,
.bubble.md-rendered h3,
.bubble.md-rendered h4,
.bubble.md-rendered h5,
.bubble.md-rendered h6{margin:.45em 0 .35em;line-height:1.25}
.bubble.md-rendered hr{border:none;border-top:1px solid var(--border)}
.bubble.md-rendered .bidi-citation,
.bubble.md-rendered .bidi-citation *{display:inline !important;white-space:nowrap !important}
.bubble.md-rendered p,
.bubble.md-rendered li,
.bubble.md-rendered blockquote,
.bubble.md-rendered td,
.bubble.md-rendered th,
.bubble.md-rendered dd,
.bubble.md-rendered dt,
.bubble.md-rendered h1,
.bubble.md-rendered h2,
.bubble.md-rendered h3,
.bubble.md-rendered h4,
.bubble.md-rendered h5,
.bubble.md-rendered h6{unicode-bidi:plaintext}

/* Custom fast model tooltip */
.model-tooltip {
  position: fixed;
  background: #111114;
  color: #ffffff;
  padding: 5px 10px;
  border-radius: 6px;
  font-size: 0.72rem;
  font-family: var(--mono);
  font-weight: 500;
  pointer-events: none;
  z-index: 99999;
  opacity: 0;
  transition: opacity 0.08s ease;
  border: 1px solid rgba(255,255,255,0.15);
  white-space: nowrap;
}
body.dark .model-tooltip {
  background: #ffffff;
  color: #111114;
  border-color: rgba(0,0,0,0.15);
}
.model-tooltip.show {
  opacity: 1;
}
</style>
</head>
<body>
<div class="app" id="app">
  <aside class="sidebar" id="sidebar">
    <div class="sidebar-hd">
      <div class="large-title">
        <svg viewBox="0 0 24 24" stroke="var(--blue)" fill="none" stroke-width="2.5" stroke-linecap="round" stroke-linejoin="round">
          <path d="M21 2l-2 2m-7.61 7.61a5.5 5.5 0 1 1-7.778 7.778 5.5 5.5 0 0 1 7.777-7.777zm0 0L15.5 7.5m0 0l3 3L22 7l-3-3m-3.5 3.5L19 4"/>
        </svg>
        <span>Janus</span>
      </div>
      <div class="sidebar-hd-btns">
        <button class="circle-btn" id="openDetailBtn" title="Back to the key" aria-label="Back to the key">
          <svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2.5" stroke-linecap="round" stroke-linejoin="round">
            <polyline points="9 18 15 12 9 6"/>
          </svg>
        </button>
        <button class="circle-btn" id="themeBtn" title="Toggle appearance" aria-label="Toggle appearance">
          <svg id="iconMoon" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2.2" stroke-linecap="round" stroke-linejoin="round">
            <path d="M21 12.79A9 9 0 1 1 11.21 3 7 7 0 0 0 21 12.79z"/>
          </svg>
          <svg id="iconSun" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2.2" stroke-linecap="round" stroke-linejoin="round" style="display:none">
            <circle cx="12" cy="12" r="5"/>
            <line x1="12" y1="1" x2="12" y2="3"/><line x1="12" y1="21" x2="12" y2="23"/>
            <line x1="4.22" y1="4.22" x2="5.64" y2="5.64"/><line x1="18.36" y1="18.36" x2="19.78" y2="19.78"/>
            <line x1="1" y1="12" x2="3" y2="12"/><line x1="21" y1="12" x2="23" y2="12"/>
            <line x1="4.22" y1="19.78" x2="5.64" y2="18.36"/><line x1="18.36" y1="5.64" x2="19.78" y2="4.22"/>
          </svg>
        </button>
        <button class="circle-btn" id="addKeyBtn" title="Add key" aria-label="Add key">
          <svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2.4" stroke-linecap="round" stroke-linejoin="round">
            <line x1="12" y1="5" x2="12" y2="19"/><line x1="5" y1="12" x2="19" y2="12"/>
          </svg>
        </button>
      </div>
    </div>
    <div class="search-wrap">
      <div class="search-field">
        <svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2.2" stroke-linecap="round" stroke-linejoin="round">
          <circle cx="11" cy="11" r="8"/><line x1="21" y1="21" x2="16.65" y2="16.65"/>
        </svg>
        <input type="text" id="keySearch" placeholder="Search" autocomplete="off" style="padding-right:64px"/>
        <span class="key-count-badge" id="keyCountBadge"></span>
        <button type="button" class="search-clear" id="keySearchClear" title="Clear search" aria-label="Clear search" onclick="clearKeySearch()">×</button>
      </div>
    </div>
    <div class="key-list" id="keyList"></div>
    <div class="sidebar-ft">
      <button class="ft-primary" id="testAllBtn">
        <svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2.5" stroke-linecap="round" stroke-linejoin="round">
          <polyline points="20 6 9 17 4 12"/>
        </svg>
        Test all
      </button>
      <button class="ft-more" id="moreBtn" title="More" aria-label="More">
        <svg viewBox="0 0 24 24" fill="currentColor" stroke="none">
          <circle cx="5" cy="12" r="1.7"/><circle cx="12" cy="12" r="1.7"/><circle cx="19" cy="12" r="1.7"/>
        </svg>
      </button>
      <div class="more-menu" id="moreMenu" role="menu">
        <div class="more-item" id="exportBtn" role="menuitem">
          <svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round" stroke-linejoin="round">
            <path d="M21 15v4a2 2 0 0 1-2 2H5a2 2 0 0 1-2-2v-4"/><polyline points="7 10 12 15 17 10"/><line x1="12" y1="15" x2="12" y2="3"/>
          </svg>
          Export opencode
        </div>
        <div class="more-item" id="exportHermesBtn" role="menuitem">
          <svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round" stroke-linejoin="round">
            <path d="M21 15v4a2 2 0 0 1-2 2H5a2 2 0 0 1-2-2v-4"/><polyline points="7 10 12 15 17 10"/><line x1="12" y1="15" x2="12" y2="3"/>
          </svg>
          Export Hermes
        </div>
        <div class="more-item" id="importBtn" role="menuitem">
          <svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round" stroke-linejoin="round">
            <path d="M21 15v4a2 2 0 0 1-2 2H5a2 2 0 0 1-2-2v-4"/><polyline points="17 8 12 3 7 8"/><line x1="12" y1="3" x2="12" y2="15"/>
          </svg>
          Import config
        </div>
        <div class="more-sep"></div>
        <div class="more-item danger" id="wipeBtn" role="menuitem">
          <svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round" stroke-linejoin="round">
            <polyline points="3 6 5 6 21 6"/><path d="M19 6v14a2 2 0 0 1-2 2H7a2 2 0 0 1-2-2V6m3 0V4a2 2 0 0 1 2-2h2a2 2 0 0 1 2 2v2"/>
          </svg>
          Delete everything
        </div>
      </div>
    </div>
  </aside>
  <main class="detail" id="detail">
    <div class="detail-topbar">
      <button class="back-btn" id="backBtn">
        <svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2.5" stroke-linecap="round" stroke-linejoin="round">
          <polyline points="15 18 9 12 15 6"/>
        </svg>
        Keys
      </button>
    </div>
    <div class="detail-scroll" id="detailScroll">
      <div class="detail-inner" id="detailInner"></div>
    </div>
  </main>
</div>
<div class="toast" id="toast" role="status" aria-live="polite"></div>

<script>
"use strict";

/* =========================================================================
   SESSION HEARTBEAT & AUTO-SHUTDOWN ON TAB CLOSE
   ========================================================================= */
(function(){
  // Generate a fresh ID for each page instance. Duplicated tabs can inherit
  // sessionStorage, so reusing a stored ID could let one tab close another.
  const sid = Math.random().toString(36).substring(2) + Date.now().toString(36);
  try { sessionStorage.setItem("janus_sid", sid); } catch(e){}
  function hb() {
    try {
      fetch("/hb", {
        method: "POST",
        headers: { "Content-Type": "application/json" },
        body: JSON.stringify({ sid: sid }),
        keepalive: true,
        cache: "no-store"
      }).catch(()=>{});
    } catch(e){}
  }
  function bye() {
    const data = JSON.stringify({ sid: sid });
    // sendBeacon + keepalive fetch: two independent chances to say goodbye.
    try {
      if (navigator.sendBeacon) {
        navigator.sendBeacon("/bye", new Blob([data], { type: "application/json" }));
      }
    } catch(e){}
    try {
      fetch("/bye", {
        method: "POST",
        headers: { "Content-Type": "application/json" },
        body: data,
        keepalive: true,
        cache: "no-store"
      }).catch(()=>{});
    } catch(e){}
  }
  window.addEventListener("pagehide", bye);
  window.addEventListener("beforeunload", bye);
  document.addEventListener("visibilitychange", () => { hb(); });
  window.addEventListener("focus", hb);
  // Beat often while visible; back off in the background. The server's TTL is
  // 120s, so a 30s background beat is still several missed beats of headroom.
  let _hbTimer=0;
  function _hbSchedule(){
    if(_hbTimer)clearInterval(_hbTimer);
    _hbTimer=setInterval(hb,(typeof document!=="undefined"&&document.hidden)?30000:10000);
  }
  document.addEventListener("visibilitychange",_hbSchedule);
  _hbSchedule();
  hb();
})();

/* =========================================================================
   CORS BYPASS PROXY INTERCEPTOR
   Automatically routes all external API requests (http:// and https://)
   to our local Perl server's /proxy endpoint. Since the requests are made
   server-side by Perl, browsers never encounter CORS errors!
   ========================================================================= */
const _origFetch = window.fetch.bind(window);
window.fetch = async function(input, init) {
  let urlStr = "";
  let options = init || {};
  let method = "GET";
  let bodyToSend = null;
  let headersToSend = null;
  let signalToSend = undefined;
  let isRequestObj = false;

  if (typeof input === "string") {
    urlStr = input;
  } else if (input instanceof URL) {
    urlStr = input.toString();
  } else if (input && typeof input === "object" && input.url) {
    // Request or Request-like object.
    urlStr = input.url || "";
    isRequestObj = true;
    method = (init && init.method) || input.method || "GET";
    headersToSend = (init && init.headers) || input.headers || {};
    signalToSend = (init && init.signal) || input.signal;
    // Only forward bodies given via init; a Request stream cannot be cloned safely.
    if (init && Object.prototype.hasOwnProperty.call(init, "body")) {
      bodyToSend = init.body;
    } else if (input.method && String(input.method).toUpperCase() !== "GET" && input.method !== "HEAD") {
      // Clone-and-read fallback for Request objects with a body.
      try {
        if (typeof input.clone === "function") {
          bodyToSend = await input.clone().text();
        }
      } catch(_) {
        // Fall through to direct fetch below.
        return _origFetch(input, init);
      }
    }
  } else {
    urlStr = String(input);
  }

  if (/^https?:\/\//i.test(urlStr)) {
    if (!isRequestObj) {
      method = (options && options.method) || "GET";
      headersToSend = (options && options.headers) || {};
      bodyToSend = (options && Object.prototype.hasOwnProperty.call(options, "body")) ? options.body : null;
      signalToSend = options && options.signal;
    }
    const headersObj = {};
    if (headersToSend) {
      try {
        if (headersToSend instanceof Headers || (typeof headersToSend.forEach === "function" && !(headersToSend instanceof Array) && Object.prototype.toString.call(headersToSend) !== "[object Object]")) {
          headersToSend.forEach((val, key) => { headersObj[key] = val; });
        } else if (Array.isArray(headersToSend)) {
          headersToSend.forEach((pair) => {
            if (Array.isArray(pair) && pair.length === 2) headersObj[pair[0]] = pair[1];
          });
        } else if (headersToSend && typeof headersToSend === "object") {
          Object.keys(headersToSend).forEach((k) => {
            const v = headersToSend[k];
            if (v !== undefined && v !== null && typeof v !== "function") headersObj[k] = String(v);
          });
        }
      } catch(_) { /* swallow header iteration errors, send what we have */ }
    }
    // Body must be JSON-safe; known non-stream types convert to text.
    let bodyForProxy = null;
    if (bodyToSend !== undefined && bodyToSend !== null) {
      if (typeof bodyToSend === "string") {
        bodyForProxy = bodyToSend;
      } else if (typeof bodyToSend === "number" || typeof bodyToSend === "boolean") {
        bodyForProxy = String(bodyToSend);
      } else if (typeof FormData !== "undefined" && bodyToSend instanceof FormData) {
        // FormData unused: skip.
        bodyForProxy = null;
      } else if (typeof URLSearchParams !== "undefined" && bodyToSend instanceof URLSearchParams) {
        bodyForProxy = bodyToSend.toString();
      } else if (typeof Blob !== "undefined" && bodyToSend instanceof Blob) {
        try { bodyForProxy = await bodyToSend.text(); } catch(_) { bodyForProxy = null; }
      } else {
        try { bodyForProxy = JSON.stringify(bodyToSend); } catch(_) { bodyForProxy = null; }
      }
    }
    const proxyPayload = {
      url: urlStr,
      method: method || "GET",
      headers: headersObj,
      body: bodyForProxy
    };
    return _origFetch("/proxy", {
      method: "POST",
      headers: { "Content-Type": "application/json" },
      body: JSON.stringify(proxyPayload),
      signal: signalToSend,
      cache: "no-store"
    });
  }
  return _origFetch(input, init || {});
};

function isAnthropicURL(e){try{const t=new URL(e).host.toLowerCase();return"api.anthropic.com"===t||t.endsWith(".anthropic.com")}catch{return!1}}
function isAnthropicProfile(e){return!!e&&("anthropic"===e.kind||isAnthropicURL(e.baseURL||""))}
function anthropicHeaders(e){return{"Content-Type":"application/json","x-api-key":e||"","anthropic-version":"2023-06-01","anthropic-dangerous-direct-browser-access":"true"}}
function anthropicEndpoint(e,t){
  const o=String(e&&e.baseURL||"https://api.anthropic.com/v1").replace(/\/+$/,"");
  return o+"/"+String(t||"").replace(/^\/+/,"")
}
async function anthropicListModels(e,sig){
  const t=await fetchWithTimeout(anthropicEndpoint(e,"models"),{method:"GET",headers:anthropicHeaders(sendKey(e)),...(sig?{signal:sig}:{})},12e3);
  if(!t.ok){
    // 404/405 often means the endpoint shape differs; fall back to a built-in list
    // but mark it so callers do not treat this as proof the key works.
    if(404===t.status||405===t.status){
      const list=ANTHROPIC_KNOWN_MODELS.slice();
      list._fallback=true; list._http=t.status;
      return list;
    }
    const e=await readErrDetail(t),o=new Error(explainError(t.status,e));throw o.http=t.status,o
  }
  const o=await t.json(),n=(o.data||o.models||[]).map(e=>({id:String(e.id||e.name||""),name:e.display_name||e.id})).filter(e=>e.id);
  if(n.length)return n;
  const list=ANTHROPIC_KNOWN_MODELS.slice(); list._fallback=true; list._http=200; return list
}
async function anthropicPing(e,t,sig){
  const o={model:t||"claude-3-5-haiku-latest",max_tokens:1,messages:[{role:"user",content:"hi"}]};
  return await fetchWithTimeout(anthropicEndpoint(e,"messages"),{method:"POST",headers:anthropicHeaders(sendKey(e)),body:JSON.stringify(o),...(sig?{signal:sig}:{})},15e3)
}

function tagModel(e){
  const t=String(e||"").toLowerCase(),o=[];
  /(^|[^a-z])(o[1345])([^a-z0-9]|$)|reason|think|-r1\b|deepseek-r|qwq|grok-.*-reason|magnum|flash-thinking|claude-.*opus|glm-4\.5.*think/.test(t)&&o.push("reasoning");
  /cod(er|ing|estral|e-)|-code(-|$)|deepseek-coder|qwen.*coder|starcoder|codex|granite-code|codellama|devstral|wizardcoder|olmocr/.test(t)&&o.push("coder");
  /vision|-vl(-|$)|-mm(-|$)|multimodal|gpt-4o|gpt-4\.1|gpt-4-turbo|gpt-5|claude-3|claude-sonnet|claude-opus|claude-haiku|gemini|llava|pixtral|-v[b0-9]|-image|omni|qwen.*-vl|internvl|molmo/.test(t)&&o.push("vision");
  /whisper|tts|-audio|voice|speech|parakeet|distil-whisper/.test(t)&&o.push("audio");
  /dall-?e|imagen|flux|stable-diffusion|sdxl|midjourney|-image-gen|playground-v/.test(t)&&o.push("image-gen");
  /embed|embedding|bge-|e5-|text-embedding|nomic-embed/.test(t)&&o.push("embed");
  /rerank|reranker/.test(t)&&o.push("rerank");
  /moe|mixtral|-a\d+b|-\d+x\d+b/.test(t)&&o.push("moe");
  /:free$|-free$/.test(t)&&o.push("free");
  const n=t.match(/-(\d{2,4})k(?:-|$)|(\d{3,4})k-context/);
  return n&&parseInt(n[1]||n[2],10)>=64&&o.push("long-ctx"),
  !o.length&&/instruct|chat|-it$|turbo|flash|mini|nano|-\d+b(-|$)/.test(t)&&o.push("chat"),
  o.length||o.push("chat"),o
}

function modelScore(e){
  const t=String(e||"").toLowerCase();let o=0;const n=tagModel(e);
  n.includes("embed")&&(o-=100);
  n.includes("audio")&&(o-=100);
  n.includes("rerank")&&(o-=100);
  n.includes("image-gen")&&(o-=80);
  n.includes("reasoning")&&(o+=40);
  n.includes("coder")&&(o+=35);
  n.includes("vision")&&(o+=15);
  n.includes("moe")&&(o+=5);
  /gpt-5/.test(t)&&(o+=60);
  /gpt-4\.1|gpt-4o(?!-mini)/.test(t)&&(o+=45);
  /claude-(opus-4|sonnet-4|4\.5|4-5)/.test(t)&&(o+=55);
  /claude-3-7|claude-3\.7|claude-3-5-sonnet|claude-3-5-haiku/.test(t)&&(o+=35);
  /gemini-2\.5|gemini-2\.0-flash/.test(t)&&(o+=40);
  /grok-(3|4)/.test(t)&&(o+=30);
  /deepseek-(v3|r1|chat)/.test(t)&&(o+=30);
  /qwen-?3|qwen2\.5-72|qwen2\.5-coder/.test(t)&&(o+=25);
  /llama-?(3\.[23]|4)/.test(t)&&(o+=25);
  /kimi-k/.test(t)&&(o+=25);
  /mistral-large|mixtral-8x22|codestral/.test(t)&&(o+=20);
  /-preview|-alpha|-beta|-experimental|-draft/.test(t)&&(o-=5);
  /-nano|-tiny|-mini(?!-high)|-1b|-3b/.test(t)&&(o-=8);
  n.includes("free")&&(o-=2);
  return o
}
function smartSortModels(e,t){const n=new Set(t||[]);return e.slice().sort((e,t)=>{const s=n.has(e.id)?1:0,a=n.has(t.id)?1:0;if(s!==a)return a-s;const r=modelScore(e.id),d=modelScore(t.id);return r!==d?d-r:e.id.localeCompare(t.id)})}

function loadState(){
  try{
    const saved=JSON.parse(localStorage.getItem(LS.profiles)||"null");
    profiles=Array.isArray(saved)?saved.filter(e=>e&&typeof e==="object"):[]
  }catch{profiles=[]}
  try{activeId=localStorage.getItem(LS.active)||null}catch{activeId=null}
  if(activeId&&!profiles.find(e=>e.id===activeId))activeId=null;
  if(!activeId&&profiles.length)activeId=profiles[0].id;
}
/* saveProfiles() serialises every profile and every conversation. It is called
   from ~28 places, including the streaming and typing paths, so calling it
   directly on each keystroke burned the main thread on a slow machine.
   saveProfiles() now coalesces to one write per frame; saveProfilesNow() forces
   an immediate write where durability matters (delete, import, page unload). */
let _saveQueued=0;
function saveProfiles(){
  if(_saveQueued)return;
  _saveQueued=(typeof requestAnimationFrame==="function")
    ?requestAnimationFrame(()=>{_saveQueued=0;saveProfilesNow()})
    :setTimeout(()=>{_saveQueued=0;saveProfilesNow()},0);
}
if(typeof window!=="undefined"){
  // A queued frame never runs if the tab is closed or backgrounded first, so
  // force the write out on the way out. pagehide covers mobile/bfcache too.
  const _flush=()=>{try{if(_saveQueued)saveProfilesNow()}catch(_){}}; 
  window.addEventListener("pagehide",_flush);
  window.addEventListener("beforeunload",_flush);
  document.addEventListener("visibilitychange",()=>{if(document.hidden)_flush()});
}
function saveProfilesNow(){
  if(_saveQueued){
    try{(typeof cancelAnimationFrame==="function")?cancelAnimationFrame(_saveQueued):clearTimeout(_saveQueued)}catch(_){}
    _saveQueued=0;
  }
  try{localStorage.setItem(LS.profiles,JSON.stringify(profiles.slice(0,200)))}
  catch{
    try{
      // Shed the chats the user is least likely to be looking at first: every
      // profile except the one currently open (index 0 is not necessarily it).
      profiles.forEach(p=>{if(p&&p.id!==activeId&&p.convo&&p.convo.length>10)p.convo=p.convo.slice(-10)});
      localStorage.setItem(LS.profiles,JSON.stringify(profiles.slice(0,100)));
      if(typeof toast==="function")toast("Storage nearly full — trimmed older chats"+(profiles.length>100?" and limited saved keys":""));
    }catch{
      try{
        profiles.forEach(p=>{if(p&&p.convo&&p.convo.length>10)p.convo=p.convo.slice(-10)});
        localStorage.setItem(LS.profiles,JSON.stringify(profiles.slice(0,100)));
        if(typeof toast==="function")toast("Storage full — every chat trimmed to its last 10 messages");
      }catch{
        if(typeof toast==="function")toast("Could not save — browser storage is full");
      }
    }
  }
}
function saveActive(){try{activeId?localStorage.setItem(LS.active,activeId):localStorage.removeItem(LS.active)}catch(_){}}
function activeProfile(){return activeId?profiles.find(e=>e.id===activeId)||null:draft}
function hostOf(e){try{return new URL(e).host}catch{return e||"—"}}
function initialsOf(e){const t=(e||"").trim().split(/\s+/).filter(Boolean);return t.length?1===t.length?t[0].slice(0,2).toUpperCase():(t[0][0]+t[1][0]).toUpperCase():"?"}
function timeAgo(e){if(!e)return"never";const t=Math.floor((Date.now()-e)/1e3);return t<60?"just now":t<3600?Math.floor(t/60)+"m ago":t<86400?Math.floor(t/3600)+"h ago":Math.floor(t/86400)+"d ago"}
function profileModelIds(e){
  const out=[],seen=new Set;
  for(const m of e&&Array.isArray(e.models)?e.models:[]){
    const id=String(m&&m.id||"").trim();
    if(id&&!seen.has(id)){seen.add(id);out.push(id)}
  }
  return out
}
function effectiveEnabledModels(e){
  const source=Array.isArray(e&&e.enabledModels)?e.enabledModels:[],
        out=[],seen=new Set;
  for(const raw of source){const id=String(raw||"").trim();if(id&&!seen.has(id)){seen.add(id);out.push(id)}}
  return out
}

function sidebarModelSummary(e){
  const preferred=effectiveEnabledModels(e);
  if(!preferred.length)return"no models enabled";
  return preferred.length>1?preferred[0]+" + "+(preferred.length-1):preferred[0]
}
function getPlaygroundModelGroups(e) {
  const selected = [];
  const others = [];
  const seen = new Set();
  
  const enabledList = effectiveEnabledModels(e);
  const isSelected = (id) => {
    if (id === e.chatModel) return true;
    return enabledList.includes(id);
  };
  
  const add = id => {
    id = String(id || "").trim();
    if (id && !seen.has(id)) {
      seen.add(id);
      if (isSelected(id)) {
        selected.push(id);
      } else {
        others.push(id);
      }
    }
  };
  
  if (e.chatModel) add(e.chatModel);
  enabledList.forEach(add);
  (e.models || []).forEach(m => add(m && m.id));
  
  return { selected, others };
}

function playgroundModelOptions(e){
  const groups = getPlaygroundModelGroups(e);
  return [...groups.selected, ...groups.others];
}
function playgroundCurrentModel(e,fallback){
  const ids=playgroundModelOptions(e),want=String(fallback||e&&e.chatModel||"").trim();
  if(!ids.length)return"";
  return want&&ids.includes(want)?want:ids[0]
}
function toast(e){const t=$("toast");t.textContent=e,t.classList.add("show"),clearTimeout(t._t),t._t=setTimeout(()=>t.classList.remove("show"),2e3)}
function providerNameFor(e){const t=PROVIDERS.find(t=>t.baseURL&&t.baseURL===e);return t?t.name:hostOf(e)}
function autoProviderName(e){const t=String(e||"").trim().replace(/^--/,"");return t?"--"+t:""}
function deriveName(e){if(!e)return"";const t=analyzeUrl(e),o=t&&!t.invalid?t.base:e,n=PROVIDERS.find(e=>e.baseURL&&e.baseURL===o);if(n&&"Custom"!==n.name)return autoProviderName(n.name);let s=hostOf(o);if(!s||"—"===s)return"";s=s.replace(/:\d+$/,"").replace(/^www\./i,"").replace(/^api\./i,"");const a=s.split(".");let i=a.length>2?a[a.length-2]:a[0];return!/^\d+$/.test(i)&&i||(i=s),autoProviderName(i.charAt(0).toUpperCase()+i.slice(1))}
function isRecognizedAutoName(e,t){const o=String(e||"").trim();if(!o)return!0;const n=deriveName(t),s=n.replace(/^--/,"");return o===n||o===s||!!PROVIDERS.some(t=>"Custom"!==t.name&&(o===t.name||o==="My "+t.name||o===autoProviderName(t.name)))}
function isAutoName(e,t){return!e||!!nameIsAuto||isRecognizedAutoName(e,t)}

function detectProviderFromKey(e){
  const t=String(e||"").trim();if(!t||t.length<8)return null;
  if(/^sk-ant-/i.test(t))return PROVIDERS.find(e=>"Anthropic"===e.name);
  if(/^sk-or-/i.test(t))return PROVIDERS.find(e=>"OpenRouter"===e.name);
  if(/^gsk_/.test(t))return PROVIDERS.find(e=>"Groq"===e.name);
  if(/^xai-/i.test(t))return PROVIDERS.find(e=>"xAI"===e.name);
  if(/^AIza[0-9A-Za-z_-]{35}$/.test(t))return PROVIDERS.find(e=>"Google AI Studio"===e.name);
  if(/^sk-[a-f0-9]{32}$/i.test(t))return PROVIDERS.find(e=>"DeepSeek"===e.name);
  if(/^ghp_|^github_pat_/.test(t))return PROVIDERS.find(e=>"GitHub Models"===e.name);
  if(/^[a-f0-9]{64}$/.test(t))return PROVIDERS.find(e=>"Together"===e.name);
  if(/^fw_/.test(t))return PROVIDERS.find(e=>"Fireworks"===e.name);
  if(/^[A-Za-z0-9]{32}$/.test(t)&&!/^AIza/.test(t))return PROVIDERS.find(e=>"Mistral"===e.name);
  if(/^nvapi-/i.test(t))return PROVIDERS.find(e=>"NVIDIA NIM"===e.name);
  if(/^sk-(proj-|svcacct-|admin-)/i.test(t))return PROVIDERS.find(e=>"OpenAI"===e.name);
  if(/^sk-[A-Za-z0-9_-]{20,}/.test(t)){const e=document.getElementById("fBaseUrl");if(e&&!e.value.trim())return PROVIDERS.find(e=>"OpenAI"===e.name)}
  return null
}
function maybeAutoDetectProvider(){
  const e=$("fApiKey"),t=$("fBaseUrl"),o=$("fName");if(!e||!t)return;
  const n=t.value.trim(),s=e.value.trim();if(!s)return;
  const a=detectProviderFromKey(s);if(!a||!a.baseURL)return;
  if(n&&n.replace(/\/+$/,"")!==a.baseURL.replace(/\/+$/,"")){
    // Don't show noisy inline hints — just toast a quick note
    return void toast("Key looks like "+a.name+". Clear URL to auto-fill.")
  }
  if(n&&n.replace(/\/+$/,"")===a.baseURL.replace(/\/+$/,""))return;
  t.value=a.baseURL;
  if(o&&isAutoName(o.value.trim(),o.dataset.forUrl||"")){o.value=deriveName(a.baseURL)||autoProviderName(a.name);o.dataset.forUrl=a.baseURL;nameIsAuto=!0}
  onUrlInput();toast("Looks like "+a.name)
}
function maybeJumpToExisting(){
  const e=$("fBaseUrl"),t=$("fApiKey");if(!e||!t)return;
  const o=e.value.trim().replace(/\/+$/,""),n=t.value.trim();
  if(!o||!n)return;
  const s=profiles.find(e=>e&&e.id!==activeId&&(e.baseURL||"").replace(/\/+$/,"")===o&&e.apiKey===n);
  s&&(toast("Already added — opened it"),selectKey(s.id))
}

function headers(e){const t={"Content-Type":"application/json"};return e&&(t.Authorization="Bearer "+e),t}
// Value actually put on the wire for a profile: the literal key, or the
// {env:VAR} placeholder (the /proxy server substitutes it from its own env).
function sendKey(e){const k=e&&e.apiKey?String(e.apiKey):"";return k.trim()?k:String(e&&e.apiKeyEnv||"")}
function clip(e){return e=String(e??""),navigator.clipboard&&navigator.clipboard.writeText&&window.isSecureContext?navigator.clipboard.writeText(e):new Promise((t,o)=>{try{const n=document.createElement("textarea");n.value=e,n.setAttribute("readonly",""),n.style.position="fixed",n.style.top="0",n.style.left="0",n.style.opacity="0",document.body.appendChild(n),n.focus(),n.select(),n.setSelectionRange(0,e.length);const s=document.execCommand("copy");document.body.removeChild(n),s?t():o(new Error("copy failed"))}catch(e){o(e)}})}
function copyText(e,t){clip(e).then(()=>toast(t||"Copied")).catch(()=>toast("Copy failed"))}

function analyzeUrl(e){
  let t,o=String(e||"").trim();if(!o)return null;
  /^https?:\/\//i.test(o)||(o=/^(127\.|0\.0\.0\.0|192\.168\.|10\.|172\.(1[6-9]|2\d|3[01])\.|\[?::1\]?)/i.test(o)||/^(localhost|host\.docker\.internal|[a-z0-9-]+\.local)(:|\/|$)/i.test(o)?"http://"+o:"https://"+o);
  try{t=new URL(o)}catch{return{invalid:!0,input:e}}
  let n=t.pathname.replace(/\/+$/,""),s="base",a=null;const i=n.match(KNOWN_ENDPOINTS);
  i&&(s="endpoint",a=i[1],n=n.slice(0,n.length-i[0].length));
  const l=t.search||"";
  return{invalid:!1,kind:s,stripped:a,base:(t.origin+n+l).replace(/\/+(?=\?|$)/,""),hasV1:/\/v\d+(\/|$)/.test(n),origin:t.origin,candidates:candidateBases(t.origin,n,l)}
}
function candidateBases(e,t,o=""){const n=[],s=e=>{(e=e.replace(/\/+(?=\?|$)/,""))&&!n.includes(e)&&n.push(e)};return s(e+t+o),/\/v\d+(\/|$)/.test(t)||(s(e+t+"/v1"+o),t&&s(e+"/v1"+o)),s(e+o),n}
function endpointsOf(e){const t=(e=String(e||"").trim()).indexOf("?");let o=e,n="";return-1!==t?(o=e.slice(0,t).replace(/\/+$/,""),n=e.slice(t)):o=e.replace(/\/+$/,""),{base:o+n,models:o+"/models"+n,chat:o+"/chat/completions"+n}}

/* Some servers (SPA static hosts with client-side routing, portals, mis-
   configured reverse proxies) answer EVERY path with HTTP 200 and an HTML
   page — so a bare 200 must not count as "this is an API". Check the payload. */
async function resServesJson(res){
  try{
    const ct=(res.headers&&res.headers.get?res.headers.get("content-type"):"")||"";
    if(/json|javascript/i.test(ct))return!0;
    const t=(await res.clone().text()).trimStart();
    return t.startsWith("{")||t.startsWith("[");
  }catch(e){return!1}
}

async function resolveBase(e,t,o,sig){
  const n=analyzeUrl(e);if(!n||n.invalid)throw new Error("Invalid URL.");
  const s=[];
  for(const e of n.candidates){
    o&&o("Trying "+e+"/models …");
    try{
      const o=await fetchWithTimeout(e+"/models",{method:"GET",headers:headers(t),...(sig?{signal:sig}:{})},12e3);
      if(o.ok){
        if(await resServesJson(o))return{base:e,res:o};
        s.push(e+" → answered a web page, not the API");
        continue;
      }
      if(401===o.status||403===o.status){const t=await readErrDetail(o),n=new Error(explainError(o.status,t));throw n.http=o.status,n.resolvedBase=e,n}
      s.push(e+" → HTTP "+o.status)
    }catch(t){
      if(t.resolvedBase)throw t;
      if("TimeoutError"===t.name)s.push(e+" → timed out");
      else{if(!(t instanceof TypeError))throw t;s.push(e+" → can't reach (CORS?)")}
    }
  }
  const a=new Error("Couldn't find a working URL. Tried:\n• "+s.join("\n• ")+"\n\nCheck the URL. Some providers block browsers (CORS).");
  throw a.probe=!0,a
}

function explainError(e,t,o){
  let n="";
  return o&&!e?n="https:"===location.protocol&&String(o).includes("TypeError")?"Your browser blocked this because the page is on HTTPS but the API is HTTP.\n\nFix:\n• Save this page and open the file from your computer, or\n• Allow insecure content for this site.":"Couldn't reach the server. Common reasons:\n• Wrong URL\n• Your local server (LM Studio / Ollama) isn't running\n• The provider blocks browsers (CORS)":
  401===e?n="Bad key (401). It's wrong, expired, or missing.":
  403===e?n="Not allowed (403). The key works but can't do this.":
  404===e?n="URL not found (404). Check the URL — it usually ends in /v1.":
  e>=300&&e<400?n="The endpoint redirected (HTTP "+e+"). A redirect loop or too many hops — check the URL (it usually ends in /v1).":
  429===e?n="Too many requests (429). Or you're out of credits.":
  e>=500?n="Server error ("+e+"). Try again in a moment.":
  e&&(n="Rejected (HTTP "+e+")."),t&&(n+="\n\nProvider says: "+t),n
}
async function readErrDetail(e){try{const t=await e.json();return t.error?.message||("string"==typeof t.error?t.error:"")||t.detail||t.message||""}catch{return""}}
function isJsonSyntaxError(e){
  return e instanceof SyntaxError
      || (e && e.name === "SyntaxError")
      || /JSON\.parse|not valid JSON|Unexpected token|JSON Parse error/i.test(String(e && e.message || e));
}
function describeJsonSyntaxError(){
  return "The server answered HTTP 200, but not with JSON data. It sent a web page or plain text instead, so the URL is probably wrong or it does not speak the OpenAI API (it usually ends in /v1). If this is your local server (LM Studio, Ollama...), make sure it is running and the URL points at its API, not its web UI.";
}
function fetchWithTimeout(e,t,o){const n=new AbortController,s=setTimeout(()=>n.abort(new DOMException("Timed out after "+o/1e3+"s","TimeoutError")),o);return t&&t.signal&&(t.signal.aborted?n.abort(t.signal.reason):t.signal.addEventListener("abort",()=>n.abort(t.signal.reason),{once:!0})),fetch(e,{...t,signal:n.signal}).finally(()=>clearTimeout(s))}

function blankProfile(){return{id:null,name:"",baseURL:"",apiKey:"",apiKeyEnv:"",providerId:"",chatModel:"",models:[],enabledModels:[],modelsSelectionExplicit:true,lastTest:null,convo:[],disabled:false}}

function moveProfileForDisabledState(id){
  const idx=profiles.findIndex(p=>p&&p.id===id);
  if(idx<0)return;
  const p=profiles.splice(idx,1)[0];
  const firstDisabled=profiles.findIndex(x=>x&&x.disabled);
  // Newly-disabled APIs go to the top of the disabled group (above older disabled APIs).
  // Re-enabled APIs go to the end of the enabled group, still above disabled APIs.
  firstDisabled<0?profiles.push(p):profiles.splice(firstDisabled,0,p);
}
function normalizeDisabledOrder(){
  if(!Array.isArray(profiles)||profiles.length<2)return;
  profiles=profiles.filter(Boolean).filter(p=>!p.disabled).concat(profiles.filter(Boolean).filter(p=>p.disabled));
}

/* Multi-stream chat: support streaming replies on multiple keys at once.
   The user can be talking to bot A and switch to bot B without bot A stopping.
   `streamingMap` is keyId -> { abortCtrl, startedAt, lastText, bubbleEl, ... } */
function _smGet(keyId){ return (window._streamingMap && window._streamingMap.get(keyId)) || null; }
function _smSet(keyId, info){ (window._streamingMap||(window._streamingMap=new Map())).set(keyId, info); }
function _smDel(keyId){ if(window._streamingMap) window._streamingMap.delete(keyId); }
function _smAny(){ return window._streamingMap && window._streamingMap.size>0; }
function _smCount(){ return window._streamingMap ? window._streamingMap.size : 0; }

/* Search used to rebuild every card's HTML on each keystroke. The cards are all
   rendered once now and the filter just toggles display, the same approach the
   model grid already uses. */
function filterKeyList(){
  const list=$("keyList");if(!list)return;
  const q=keySearch.toLowerCase().trim();
  const cards=list.querySelectorAll(".key-card");
  let shown=0;
  cards.forEach(card=>{
    const hay=card.dataset.search||"";
    const match=!q||hay.includes(q);
    card.style.display=match?"":"none";
    if(match)shown++;
  });
  const none=$("keyListNoMatch");
  if(none)none.style.display=(!shown&&cards.length)?"":"none";
}

/* Quiet "total N" count on the right of the sidebar search. It is hidden the
   moment you start typing so it never competes with the result list. */
function updateKeyCountBadge(){
  const b=$("keyCountBadge"); if(!b)return;
  const total=profiles.length;
  b.textContent = total ? ("total "+total) : "";
  b.classList.toggle("hide", !!String(keySearch||"").trim() || !total);
}
function renderKeyList(){
  updateKeyCountBadge();
  syncOpenKeyFlag();
  const e=$("keyList");
  if(!profiles.length){e.innerHTML='<div class="empty-list">No keys yet.<br>Tap <b>+</b> to add one.</div>';return}
  e.innerHTML=profiles.map(e=>{
    const t=e.lastTest,o=t?t.ok?"ok":"err":"",n=!draft&&e.id===activeId,
          a=sidebarModelSummary(e),
          isDis=!!e.disabled,
          hay=((e.name||"")+" "+hostOf(e.baseURL)).toLowerCase();
    return'<div class="key-card'+(n?" active":"")+(isDis?" is-disabled":"")+'" data-id="'+esc(e.id)+'" data-search="'+esc(hay)+'" onclick="selectKey(\''+esc(e.id)+'\')">'
      +'<div class="key-card-header">'
      +'<span class="key-card-name">'+esc(e.name||"Untitled")+'</span>'
      +'<span style="display:flex;align-items:center;gap:4px"><button class="key-disable-btn" title="'+(isDis?"Enable":"Disable")+' this API" onclick="event.stopPropagation();toggleKeyDisabled(\''+esc(e.id)+'\')"><svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round" stroke-linejoin="round">'+(isDis?'<path d="M1 12s4-8 11-8 11 8 11 8-4 8-11 8-11-8-11-8z"/><circle cx="12" cy="12" r="3"/>':'<path d="M17.94 17.94A10.07 10.07 0 0 1 12 20c-7 0-11-8-11-8a18.45 18.45 0 0 1 5.06-5.94"/><path d="M1 12s4-8 11-8 11 8 11 8-4 8-11 8-11-8-11-8z"/><circle cx="12" cy="12" r="3"/><line x1="1" y1="1" x2="23" y2="23"/>')+'</svg></button><span class="status-dot '+o+'"></span><span class="drag-grip" title="Drag or hold to reorder" style="cursor:grab;opacity:0.3;display:inline-flex" onclick="event.stopPropagation()"><svg width="12" height="12" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2.5" stroke-linecap="round"><circle cx="9" cy="5" r="1"/><circle cx="9" cy="12" r="1"/><circle cx="9" cy="19" r="1"/><circle cx="15" cy="5" r="1"/><circle cx="15" cy="12" r="1"/><circle cx="15" cy="19" r="1"/></svg></span></span>'
      +'</div>'
      +(e.baseURL?'<div class="key-card-url">'+esc(hostOf(e.baseURL))+'</div>':"")
      +'<div class="key-card-meta">'
      +'<span class="key-card-model" title="'+esc(a)+'">'+esc(a)+'</span>'
      +(isDis?'<span class="key-card-disabled"><span class="key-card-disabled-dot"></span>Disabled</span>':"")
      +'</div></div>'
  }).join("")+'<div class="empty-list" id="keyListNoMatch" style="display:none">No matches.</div>';
  initDragReorder();
  filterKeyList();
  refreshSidebarStreaming();
}

/* Choosing/toggling models only changes the small model line on ONE card.
   Rebuilding the whole list for that (renderKeyList) destroyed and recreated
   every card, so all of them visibly flashed on each pick. Patch the single
   card's text in place instead. */
function updateKeyCardModel(e){
  if(!e||!e.id)return;
  const cards=document.querySelectorAll("#keyList .key-card");
  for(let i=0;i<cards.length;i++){
    if(cards[i].getAttribute("data-id")!==e.id)continue;
    const m=cards[i].querySelector(".key-card-model");
    if(m){const a=sidebarModelSummary(e);m.textContent=a;m.title=a;}
    break;
  }
}

function clearKeySearch(){
  keySearch = "";
  const el = $("keySearch"); if(el) el.value = "";
  const c = $("keySearchClear"); if(c) c.classList.remove("show");
  updateKeyCountBadge();
  filterKeyList();
}
function clearModelSearch(){
  modelFilter="";
  const el=$("modelSearch");if(el)el.value="";
  applySetupModelFilter()
}
function initDragReorder(){
  var pl=document.getElementById('keyList');
  if(!pl||pl._dragBound)return;
  pl._dragBound=1;
  var lt=null,dragging=false,dragId=null,dragEl=null,ind=null,pressY=0,didDrag=false;
  function cards(){return Array.from(pl.querySelectorAll('.key-card'));}
  function itemsExcludingSource(){return cards().filter(function(b){return b!==dragEl});}
  function mkInd(){if(!ind){ind=document.createElement('div');ind.className='drop-indicator';}ind.style.display='';}
  function rmInd(){if(ind&&ind.parentNode)ind.remove();}
  function dropIdx(y){
    var items=itemsExcludingSource();
    if(!items.length)return 0;
    for(var i=0;i<items.length;i++){
      var r=items[i].getBoundingClientRect();
      if(y<r.top+r.height/2)return i;
    }
    return items.length;
  }
  function posInd(y){
    var items=itemsExcludingSource();
    mkInd();
    if(!ind.parentNode||ind.parentNode!==pl)pl.appendChild(ind);
    if(!items.length)return pl.appendChild(ind);
    var idx=dropIdx(y);
    if(idx===0)pl.insertBefore(ind,items[0]);
    else if(idx>=items.length)pl.insertBefore(ind,items[items.length-1].nextSibling);
    else pl.insertBefore(ind,items[idx]);
  }
  function startDrag(btn,y){
    if(keySearch){toast("Clear search before reordering");return}
    dragging=true;dragId=btn.dataset.id;dragEl=btn;pressY=y;
    pl.classList.add('dragging');btn.classList.add('drag-source');
    posInd(y);
    try{navigator.vibrate&&navigator.vibrate(30)}catch(x){}
  }
  function beginHold(btn,y){
    pressY=y;clearTimeout(lt);
    lt=setTimeout(function(){lt=null;startDrag(btn,y);},260);
  }
  function cancelHold(){clearTimeout(lt);lt=null;}
  function finishDrag(save){
    cancelHold();
    if(!dragging)return;
    dragging=false;pl.classList.remove('dragging');
    if(dragEl)dragEl.classList.remove('drag-source');
    if(save&&dragEl&&dragId){
      var items=itemsExcludingSource();
      var idx=dropIdx(pressY);
      var targetId=idx<items.length&&items[idx]?items[idx].dataset.id:null;
      var realSi=profiles.findIndex(function(p){return p.id===dragId});
      if(realSi>=0){
        var moved=profiles.splice(realSi,1)[0];
        if(targetId){
          var realDi=profiles.findIndex(function(p){return p.id===targetId});
          if(realDi<0)realDi=profiles.length;
          profiles.splice(realDi,0,moved);
        }else{
          profiles.push(moved);
        }
        normalizeDisabledOrder();saveProfiles();renderKeyList();
      }
    }
    rmInd();dragId=null;dragEl=null;didDrag=true;
    setTimeout(function(){didDrag=false;},300);
  }
  pl.addEventListener('mousedown',function(e){
    if(e.button!==0)return;
    var btn=e.target.closest('.key-card');
    if(!btn)return;
    if(e.target.closest('.drag-grip'))startDrag(btn,e.clientY);
    else beginHold(btn,e.clientY);
  });
  pl.addEventListener('touchstart',function(e){
    var btn=e.target.closest('.key-card');
    if(!btn)return;
    if(e.target.closest('.drag-grip'))startDrag(btn,e.touches[0].clientY);
    else beginHold(btn,e.touches[0].clientY);
  },{passive:true});
  document.addEventListener('mousemove',function(e){
    if(!dragging){if(lt&&Math.abs(e.clientY-pressY)>8)cancelHold();return;}
    e.preventDefault();pressY=e.clientY;posInd(e.clientY);
  });
  document.addEventListener('mouseup',function(e){
    if(dragging){e.preventDefault();e.stopPropagation();finishDrag(true);return;}
    cancelHold();
  });
  document.addEventListener('touchmove',function(e){
    if(!dragging){if(lt&&Math.abs(e.touches[0].clientY-pressY)>8)cancelHold();return;}
    e.preventDefault();pressY=e.touches[0].clientY;posInd(e.touches[0].clientY);
  },{passive:false});
  document.addEventListener('touchend',function(){if(dragging){finishDrag(true);return;}cancelHold();});
  document.addEventListener('touchcancel',function(){cancelHold();if(dragging)finishDrag(false);});
  pl.addEventListener('mouseleave',function(){cancelHold();});
  pl.addEventListener('contextmenu',function(e){if(lt||dragging)e.preventDefault();});
  pl.addEventListener('click',function(e){if(didDrag){e.preventDefault();e.stopPropagation();}},{capture:true});
}

function formIsDirty(){
  if("setup"!==activeTab)return!1;
  const e=$("fName"),t=$("fBaseUrl"),o=$("fApiKey");if(!e||!t||!o)return!1;
  const n=activeProfile(),s=readForm(),a=n?.name||"";
  // Treat cleared name as a change; also track env-key placeholder field.
  return s.name!==a||s.baseURL!==(n?.baseURL||"")||s.apiKey!==(n?.apiKey||"")||(s.apiKeyEnv||"")!==(n?.apiKeyEnv||"")
}
function confirmNavAway(){return!formIsDirty()||confirm("You have unsaved changes. Throw them away?")}

/* Selecting a key only moves the highlight between cards. Rebuilding the
   whole list there (renderKeyList) destroyed and re-created every card on
   each tap, so all of them visibly flashed on every selection. Swap the
   class on the affected cards and leave the rest of the list alone. */
function setActiveKeyCard(id){
  const list=$("keyList");if(!list)return;
  const cur=list.querySelector(".key-card.active");let next=null;
  if(id){
    const cards=list.querySelectorAll(".key-card");
    for(let i=0;i<cards.length;i++)
      if(cards[i].getAttribute("data-id")===id){next=cards[i];break;}
  }
  if(cur===next)return;
  if(cur)cur.classList.remove("active");
  if(next&&!draft)next.classList.add("active");
  syncOpenKeyFlag();
}

function selectKey(e){
  /* Tapping the key you are already on used to return early. On a narrow
     screen the detail pane is parked off-canvas after you press "Keys", so
     that early return left you stranded on the sidebar with no way back.
     Re-open the pane first, then bail out of the (unnecessary) re-render. */
  if(e===activeId){showDetailMobile();return}
  if(!confirmNavAway())return;
  const t=profiles.find(t=>t.id===e);if(!t)return;
  activeId=e;draft=null;saveActive();
  // Switching to another key always lands on Setup. Restoring that key's last
  // tab used to drop you straight back into a chat you had left, which is
  // disorienting and made the app feel like it was stuck in Chat.
  activeTab="setup";
  _pgShowAll=false;
  modelFilter="";
  setActiveKeyCard(e);renderDetail();showDetailMobile();
  // Make sure the send/stop button reflects the current key's streaming state
  updateSendStopBtn();
}

function newKey(){
  if(!confirmNavAway())return;
  activeId=null;saveActive();draft=blankProfile();
  activeTab="setup";modelFilter="";
  setActiveKeyCard(null);renderDetail();showDetailMobile();
  setTimeout(()=>{const e=$("fBaseUrl");e&&e.focus()},50)
}

function showDetailMobile(){$("app").classList.add("show-detail");syncOpenKeyFlag()}
function showListMobile(){$("app").classList.remove("show-detail");syncOpenKeyFlag()}
/* .has-open-key drives the "forward" arrow in the sidebar header: it only
   appears when there is actually a key open behind the list. */
function syncOpenKeyFlag(){try{$("app").classList.toggle("has-open-key",!!(activeId||draft))}catch(e){}}
/* Crossing the 860px breakpoint (resize, rotate, split-screen) must not strand
   the user on an empty sidebar or a detached detail pane. */
(function(){var mq;try{mq=window.matchMedia("(max-width:1100px)")}catch(e){return}
  var sync=function(){try{
    if(mq.matches){ if(activeId||draft) showDetailMobile(); }
    else { $("app").classList.remove("show-detail"); }
  }catch(e){}};
  if(mq.addEventListener)mq.addEventListener("change",sync);
  else if(mq.addListener)mq.addListener(sync);
  window.addEventListener("resize",sync,{passive:true});
  window.addEventListener("orientationchange",sync);
})();

const PANE_IDS={setup:"paneSetup",playground:"panePlayground",jsonc:"paneJsonc"};

function paneHTMLFor(tab,p){
  return "setup"===tab?setupPaneHTML(p)
       : "playground"===tab?playgroundPaneHTML(p)
       : jsoncPaneHTML(p);
}

/* Switching tabs used to call renderDetail(), which rebuilt all three panes —
   including re-parsing the Markdown of every chat message — even when moving
   between Setup and Config. Only the pane being opened is rebuilt now, and it
   fades in on its own so nothing cross-fades. */
function switchTab(tab,force){
  if(!PANE_IDS[tab])return;
  if(tab===activeTab&&!force)return;
  const p=activeProfile();
  if(!p)return;
  activeTab=tab;
  p._tab=tab;
  if(p.id)saveProfiles();
  if(modelTooltipEl)modelTooltipEl.classList.remove("show");
  document.querySelectorAll("#segmented .tab-btn").forEach(b=>b.classList.toggle("active",b.dataset.tab===tab));
  const target=$(PANE_IDS[tab]);
  for(const key in PANE_IDS){
    if(key===tab)continue;
    const el=$(PANE_IDS[key]);
    if(el)el.style.display="none";
  }
  if(!target)return void renderDetail();
  target.innerHTML=paneHTMLFor(tab,p);
  target.style.display="block";
  target.classList.add("pane-fade","pane-in");
  // Read a layout value so the browser registers the 0-opacity start state.
  void target.offsetHeight;
  target.classList.remove("pane-in");
  wireDetailEvents(p);
  positionSegThumb();
  if("playground"===tab){
    playgroundEnhanceBubbles(p.convo||[]);
    const log=$("pgLog");if(log)log.scrollTop=log.scrollHeight;
  }
  updateSendStopBtn();
}

function renderDetail(){
  const e=$("pgInput"),t=e?e.value:"",o=$("pgLog"),
        dist=o?o.scrollHeight-o.scrollTop-o.clientHeight:0,
        n=!o||dist<40,
        s=activeProfile();
  // Fade the pane in only when the SELECTED KEY changed. Routine re-renders of
  // the same key (test finished, stream ended, model changed) must not pulse.
  // Same cheap opacity-only technique the tab switch already uses.
  const keyNow=s?(s.id||"draft"):"none",
        keyChanged=keyNow!==window._detailKeyLast;
  window._detailKeyLast=keyNow;
  if(!s)return void($("detailInner").innerHTML=emptyDetailHTML());
  $("detailInner").innerHTML=detailHTML(s);
  if(keyChanged){
    const inner=$("detailInner");
    inner.classList.add("pane-fade","pane-in");
    void inner.offsetHeight;
    inner.classList.remove("pane-in");
  }
  wireDetailEvents(s);positionSegThumb();
  playgroundEnhanceBubbles(s.convo||[]);
  if(t){const e=$("pgInput");e&&!e.disabled&&(e.value=t,e.dispatchEvent(new Event("input")))}
  // innerHTML resets scroll: pin back if the user was at the bottom.
  const a=$("pgLog");
  if(a)a.scrollTop=(n||keyChanged)?a.scrollHeight:Math.max(0,a.scrollHeight-a.clientHeight-dist);
  // The composer is rebuilt by this render and #pgStop is display:none in CSS,
  // so a re-render during a live stream would otherwise hide the Stop button.
  updateSendStopBtn()
}

function emptyDetailHTML(){
  return'<div class="empty-detail" style="height:calc(100dvh - 40px)">'
    +'<div class="icon-wrap"><svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.7" stroke-linecap="round" stroke-linejoin="round">'
    +'<path d="M21 2l-2 2m-7.61 7.61a5.5 5.5 0 1 1-7.778 7.778 5.5 5.5 0 0 1 7.777-7.777zm0 0L15.5 7.5m0 0l3 3L22 7l-3-3m-3.5 3.5L19 4"/></svg></div>'
    +'<h2>No key selected</h2>'
    +'<p>Pick a key on the left, or add one to test and chat.</p>'
    +'<button class="btn primary" id="emptyAddBtn" onclick="newKey()">Add a key</button></div>'
}

function statusPillHTML(e){
  if(e.disabled)return'<span class="pill pill-disabled"><span class="dot"></span>Disabled</span>';
  const t=e.lastTest;
  return e.id?
    t?
      t.ok?'<span class="pill ok"><span class="dot"></span>Works</span>':
      '<span class="pill err"><span class="dot"></span>Failed</span>'
    :'<span class="pill neutral"><span class="dot"></span>Not tested</span>'
  :'<span class="pill neutral"><span class="dot"></span>New</span>'
}

function detailHTML(e){
  return'<div class="detail-header">'
    +'<div class="detail-title-row">'
    +'<div class="detail-title">'+esc(e.name||"New key")+'</div>'
    +statusPillHTML(e)
    +'</div>'
    +'<div class="detail-sub">'+(e.disabled?'<span class="pill pill-disabled" style="margin-right:6px"><span class="dot"></span>Disabled</span>':"")+(e.baseURL?esc(hostOf(e.baseURL)):"Fill in the fields below")+'</div>'
    +'</div>'
    +'<div class="segmented" id="segmented">'
    +'<div class="seg-thumb" id="segThumb"></div>'
    +'<button class="tab-btn'+("setup"===activeTab?" active":"")+'" data-tab="setup">Setup</button>'
    +'<button class="tab-btn'+("playground"===activeTab?" active":"")+'" data-tab="playground">Chat</button>'
    +'<button class="tab-btn'+("jsonc"===activeTab?" active":"")+'" data-tab="jsonc">Config</button>'
    +'</div>'
    +'<div id="paneSetup" style="display:'+("setup"===activeTab?"block":"none")+'">'+setupPaneHTML(e)+'</div>'
    +'<div id="panePlayground" style="display:'+("playground"===activeTab?"block":"none")+'">'+playgroundPaneHTML(e)+'</div>'
    +'<div id="paneJsonc" style="display:'+("jsonc"===activeTab?"block":"none")+'">'+jsoncPaneHTML(e)+'</div>'
}

function setupPaneHTML(e){
  const t=e.models||[];let o="";
  // Check if this key has a test in flight
  const inflight = (window._inFlightTests && window._inFlightTests.get(e.id)) || null;
  o+='<div class="group"><div class="group-title">Provider</div><div class="group-card"><div class="chip-scroll-wrap"><div class="chip-scroll" id="providerRow"></div></div></div></div>';

  o+='<div class="group">'
    +'<div class="group-title details-title">'
    +'<span class="dt-label">Details</span>'
    +(e.id?'<span class="dt-actions">'
        +'<button class="mini-copy mini-copy-front mini-copy-first" onclick="copyModelConfig(\''+esc(e.id)+'\', event)" title="Copy summary as text" aria-label="Copy summary as text">'
        +'<svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2.2" stroke-linecap="round" stroke-linejoin="round"><rect x="9" y="9" width="13" height="13" rx="2"/><path d="M5 15H4a2 2 0 0 1-2-2V4a2 2 0 0 1 2-2h9 a2 2 0 0 1 2 2v1"/></svg>'
        +'</button>'
        +'<button class="mini-copy mini-copy-front" onclick="copyOpenCode(\''+esc(e.id)+'\', event)" title="Copy opencode config" aria-label="Copy opencode config">'
        +'<svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2.2" stroke-linecap="round" stroke-linejoin="round"><polyline points="16 18 22 12 16 6"/><polyline points="8 6 2 12 8 18"/></svg>'
        +'</button>'
        +'</span>':'')
    +'</div><div class="group-card">'
    +'<div class="row row-field"><label>Name</label><input type="text" id="fName" placeholder="My key" value="'+esc(e.name)+'" autocomplete="off"></div>'
    +'<div class="row row-field"><label>URL</label><input type="text" id="fBaseUrl" placeholder="https://api.openai.com/v1" value="'+esc(e.baseURL)+'" autocomplete="off" style="font-family:var(--mono);font-size:.85rem"></div>'
    +'<div class="row row-field"><label>API key</label><div class="key-input-wrap"><input type="text" id="fApiKey" placeholder="sk-… or {env:VAR}" value="'+esc(e.apiKey||e.apiKeyEnv||"")+'" autocomplete="off" style="font-family:var(--mono);font-size:.85rem"><button class="eye-btn" id="keyCopy" title="Copy API key" aria-label="Copy API key"><svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2.2" stroke-linecap="round" stroke-linejoin="round"><rect x="9" y="9" width="13" height="13" rx="2"/><path d="M5 15H4a2 2 0 0 1-2-2V4a2 2 0 0 1 2-2h9 a2 2 0 0 1 2 2v1"/></svg></button></div></div>'
    +'</div></div>';


  if(e.baseURL){
    const t=endpointsOf(e.baseURL);
    o+='<div class="group"><div class="group-title">URLs</div><div class="group-card">'
      +epRow("Base",t.base,"base")+epRow("Models",t.models,"models")+epRow("Chat",t.chat,"chat")
      +'</div></div>'
  }

  o+='<div class="group"><div class="group-title" style="display:flex;justify-content:space-between;align-items:center;gap:8px">'
    +'<span>Models'+(t.length?' · <b class="pane-setup-count">'+effectiveEnabledModels(e).length+'</b> of '+t.length+' on':"")+'</span>'
    +'</div><div class="group-card">';

  if(t.length){
    const n=modelFilter.toLowerCase().trim(),
          allModels=smartSortModels(t.slice(),null),
          shown=allModels.filter(m=>String(m.id||"").toLowerCase().includes(n)).length;
    // Always show model search and bulk controls whenever models are already
    // available, whether they came from a previous fetch or an imported config.
    o+='<div class="model-search" style="display:flex;gap:6px;align-items:center"><div class="model-search-field" style="flex:1"><svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round" stroke-linejoin="round"><circle cx="11" cy="11" r="8"/><line x1="21" y1="21" x2="16.65" y2="16.65"/></svg>'
      +'<input type="text" id="modelSearch" placeholder="Search — click to include" value="'+esc(modelFilter)+'" style="padding-right:88px">'
      +'<button type="button" class="search-clear'+(modelFilter?" show":"")+'" style="right:62px" title="Clear search" aria-label="Clear search" onclick="clearModelSearch()">×</button>'
      +'<span class="model-count-badge" id="modelCountBadge" style="right:14px">'+(n?shown+" / "+t.length:t.length+" total")+'</span></div>'
      +'<button class="tinybtn icon-only" data-model-bulk="all" title="Enable all models" aria-label="Enable all models"><svg viewBox="0 0 24 24"><rect x="3" y="3" width="18" height="18" rx="3"/><polyline points="7 12 10.5 15.5 17 8.5"/></svg></button>'
      +'<button class="tinybtn icon-only" data-model-bulk="none" title="Disable all models" aria-label="Disable all models"><svg viewBox="0 0 24 24"><rect x="3" y="3" width="18" height="18" rx="3"/><line x1="8" y1="8" x2="16" y2="16"/><line x1="16" y1="8" x2="8" y2="16"/></svg></button>'
      +'</div>';
    o+='<div class="model-scroll" id="modelScroll"><div class="model-grid">';
    allModels.forEach(t=>{
      const id=String(t.id||""),isOn=isModelEnabled(e,id),matches=!n||id.toLowerCase().includes(n);
      o+='<div class="model-pill'+(isOn?" on":" off")+'" data-id="'+esc(id)+'" style="'+(matches?"":"display:none")+'">'
        +'<span class="model-pill-name">'+esc(id)+'</span>'
        +'<button class="model-pill-copy" data-model-action="copy" title="Copy ID" aria-label="Copy model ID"><svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2.2" stroke-linecap="round" stroke-linejoin="round"><rect x="9" y="9" width="13" height="13" rx="2"/><path d="M5 15H4a2 2 0 0 1-2-2V4a2 2 0 0 1 2-2h9a2 2 0 0 1 2 2v1"/></svg></button>'
        +'</div>'
    });
    o+='</div><div class="placeholder-row" id="modelNoMatches" style="'+(shown?"display:none":"")+'">Nothing matches.</div></div>'
  }else o+='<div class="placeholder-row">'+(e.baseURL?"No models yet — click <b>Fetch models</b> to load them.":"Add a URL first.")+'</div>';

  o+='</div></div>';
  o+='<div class="btn-row setup-actions-bottom"><button class="btn secondary" id="fetchModelsBtn"'+(inflight&&inflight.kind==='fetch'?' disabled':'')+'>'+(inflight&&inflight.kind==='fetch'?'<span class="spinner"></span> Fetching models':'Fetch models')+'</button><button class="btn primary" id="testBtn"'+(inflight&&inflight.kind==='test'?' disabled':'')+'>'+(inflight&&inflight.kind==='test'?'<span class="spinner"></span> Testing':'Test')+'</button><button class="btn plain" id="saveOnlyBtn">Save</button>'
    +(e.id?'<button class="btn plain danger" id="deleteBtn">Delete</button>':"")
    +'</div><div id="connStatus" class="banner'+(inflight?' show info':'')+'">'+(inflight?(inflight.kind==='fetch'?'Fetching models…':'Testing…'):'')+'</div><div class="metric-row" id="testMetrics"></div>';

  return o
}

function epRow(e,t,o){
  return'<div class="row ep-row"><span class="ep-label">'+esc(e)+'</span><code class="ep-val" title="'+esc(t)+'">'+esc(t)+'</code>'
    +'<button class="mini-copy" data-ep="'+o+'"><svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2.2" stroke-linecap="round" stroke-linejoin="round"><rect x="9" y="9" width="13" height="13" rx="2"/><path d="M5 15H4a2 2 0 0 1-2-2V4a2 2 0 0 1 2-2h9 a2 2 0 0 1 2 2v1"/></svg></button></div>'
}
function isModelEnabled(e,t){return effectiveEnabledModels(e).includes(String(t||""))}
function modelListFromAny(v){
  const out=[],seen=new Set;
  const add=(id,name,fromConfig)=>{
    id=String(id||"").trim();
    if(!id||seen.has(id))return;
    seen.add(id);out.push({id:id,name:String(name||id),fromConfig:!!fromConfig});
  };
  if(Array.isArray(v)){
    v.forEach(m=>{
      if(typeof m==="string")add(m,m,true);
      else if(m&&typeof m==="object")add(m.id||m.name||m.model,m.name||m.id||m.model,m.fromConfig!==false);
    });
  }else if(v&&typeof v==="object"){
    Object.keys(v).forEach(id=>{
      const m=v[id];
      add(id,(m&&typeof m==="object"&&(m.name||m.id))||id,true);
    });
  }
  return out;
}
function syncProfileModels(p){
  if(!p)return p;
  Array.isArray(p.models)||(p.models=[]);
  Array.isArray(p.enabledModels)||(p.enabledModels=[]);
  const seen=new Set, out=[];
  const add=(id,name,fromConfig)=>{
    id=String(id||"").trim();
    if(!id||seen.has(id))return;
    seen.add(id);out.push({id:id,name:name||id,fromConfig:!!fromConfig});
  };
  (p.models||[]).forEach(m=>add(m&&m.id,m&&m.name,m&&m.fromConfig));
  // Keep models that came from the config even if the provider's /models fetch no longer returns them.
  (p.enabledModels||[]).forEach(id=>add(id,id,true));
  if(p.chatModel)add(p.chatModel,p.chatModel,true);
  p.models=out;
  p.enabledModels=p.enabledModels.map(id=>String(id||"").trim()).filter(Boolean)
    .filter((id,i,a)=>a.indexOf(id)===i);
  if("model" in p)delete p.model;
  return p;
}
function mergeFetchedModels(p, fetched){
  const seen=new Set, out=[];
  const add=(m,fromConfig)=>{
    const id=String((m&&m.id)||m||"").trim();
    if(!id||seen.has(id))return;
    seen.add(id);out.push({id:id,name:(m&&m.name)||id,fromConfig:!!fromConfig});
  };
  // Preserve config-imported and explicitly selected models, but let
  // obsolete unselected models disappear when a fresh provider list arrives.
  (p&&Array.isArray(p.models)?p.models:[]).filter(m=>m&&m.fromConfig).forEach(m=>add(m,true));
  (p&&Array.isArray(p.enabledModels)?p.enabledModels:[]).forEach(id=>add({id:id,name:id},true));
  (Array.isArray(fetched)?fetched:[]).forEach(m=>add(m,false));
  return out;
}
function refreshSetupModelControls(e){
  if(!e)return;
  const enabled=new Set(effectiveEnabledModels(e));
  document.querySelectorAll("#modelScroll .model-pill").forEach(pill=>{
    const id=String(pill.dataset.id||""),on=enabled.has(id);
    pill.classList.toggle("on",on);pill.classList.toggle("off",!on);
  });
  const count=document.querySelector(".pane-setup-count");if(count)count.textContent=enabled.size;
  const sub=document.querySelector(".detail-sub"),urlInput=$("fBaseUrl"),base=String(urlInput?urlInput.value:e.baseURL||"").trim();
  if(sub&&base)sub.innerHTML=(e.disabled?'<span class="pill pill-disabled" style="margin-right:6px"><span class="dot"></span>Disabled</span>':"")+esc(hostOf(base))
}
function applySetupModelFilter(){
  const input=$("modelSearch"),q=String(input?input.value:modelFilter||"").toLowerCase().trim();
  modelFilter=input?input.value:modelFilter;
  let shown=0,total=0;
  document.querySelectorAll("#modelScroll .model-pill").forEach(pill=>{
    total++;const match=!q||String(pill.dataset.id||"").toLowerCase().includes(q);
    pill.style.display=match?"":"none";if(match)shown++
  });
  const badge=$("modelCountBadge");if(badge)badge.textContent=q?shown+" / "+total:total+" total";
  const empty=$("modelNoMatches");if(empty)empty.style.display=shown?"none":"";
  const clear=input&&input.parentNode?input.parentNode.querySelector(".search-clear"):null;
  if(clear)clear.classList.toggle("show",!!modelFilter);
  // Filtering can hide the pill under the cursor without a mouseout ever
  // firing, which would leave the fixed tooltip floating on screen.
  if(modelTooltipEl)modelTooltipEl.classList.remove("show")
}
function togglePillEnabled(e,t){
  const o=profiles.find(p=>p.id===e)||activeProfile();if(!o)return;
  const selected=new Set(effectiveEnabledModels(o)),id=String(t||"");
  selected.has(id)?selected.delete(id):selected.add(id);
  o.enabledModels=Array.from(selected);o.modelsSelectionExplicit=true;
  saveProfiles();refreshSetupModelControls(o);updateKeyCardModel(o)
}
function copyModelId(e){clip(e).then(()=>toast("Copied "+e)).catch(()=>toast("Copy failed"))}
function bulkModels(e,t){
  const o=profiles.find(p=>p.id===e)||activeProfile();if(!o)return;
  if("all"===t){o.enabledModels=profileModelIds(o);toast("Enabled all "+o.enabledModels.length+" models")}
  else if("none"===t){o.enabledModels=[];toast("Disabled all models")}
  else return;
  o.modelsSelectionExplicit=true;
  saveProfiles();refreshSetupModelControls(o);updateKeyCardModel(o)
}
function _jsoncStats(e){
  try{
    const t=parseJsonc(e),o=t.provider||{};let n=0;
    for(const e of Object.keys(o)){const t=o[e]?.models||{};n+=Object.keys(t).length}
    return{ok:!0,providers:Object.keys(o).length,models:n}
  }catch(e){return{ok:!1,error:e.message}}
}
function jsoncPaneHTML(e){
  const t=e&&e.baseURL?buildOpenCodeConfig([e]):"// Fill in Setup first.",
        o=profiles.filter(e=>e&&e.baseURL),
        n=o.length?buildOpenCodeConfig(o):t,
        s=_jsoncStats(t),a=_jsoncStats(n),
        statRender=i=>i.ok?`<span class="jstat ok">✓ ${i.providers} key${1===i.providers?"":"s"} · ${i.models} model${1===i.models?"":"s"}</span>`:`<span class="jstat err">✗ ${esc(i.error||"invalid")}</span>`;
  return`\n  <div class="group">`
    +`\n    <div class="group-title">`
    +`\n      <span>opencode config</span>`
    +`\n    </div>`
    +`\n    <div class="group-card" style="padding:0">`
    +`\n      <div class="jtabs">`
    +`\n        <button class="jtab active" data-jtab="this" onclick="switchJsoncTab('this')">This key</button>`
    +`\n        <button class="jtab" data-jtab="all" onclick="switchJsoncTab('all')">All keys (merged)</button>`
    +`\n        <span style="flex:1"></span>`
    +`\n        <span id="jStat" style="padding:6px 10px">${statRender(s)}</span>`
    +`\n        <button class="jcopy" id="jCopyBtn" title="Copy this config" aria-label="Copy this config" onclick="copyJsoncPane(document.querySelector('.jtab.active')?.dataset.jtab||'this')"><svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round" stroke-linejoin="round"><rect x="9" y="9" width="11" height="11" rx="2"/><path d="M5 15V5a2 2 0 0 1 2-2h10"/></svg></button>`
    +`\n      </div>`
    +`\n      <pre class="jcode" id="jcodeThis" data-stat='${esc(JSON.stringify(s))}'><code>${esc(t)}</code></pre>`
    +`\n      <pre class="jcode" id="jcodeAll" data-stat='${esc(JSON.stringify(a))}' style="display:none"><code>${esc(n)}</code></pre>`
    +`\n    </div>`
    +`\n  </div>`

}
function switchJsoncTab(e){
  document.querySelectorAll(".jtab").forEach(t=>t.classList.toggle("active",t.dataset.jtab===e));
  const t=$("jcodeThis"),o=$("jcodeAll");if(!t||!o)return;
  t.style.display="this"===e?"block":"none";
  o.style.display="all"===e?"block":"none";
  const n=$("jStat");if(!n)return;
  const s="this"===e?t:o;
  try{
    const e=JSON.parse(s.dataset.stat||"{}");
    n.innerHTML=e.ok?`<span class="jstat ok">✓ ${e.providers} key${1===e.providers?"":"s"} · ${e.models} model${1===e.models?"":"s"}</span>`:`<span class="jstat err">✗ ${esc(e.error||"invalid")}</span>`
  }catch{}
}
function copyJsoncPane(e){
  const t=activeProfile();
  clip(buildOpenCodeConfig("all"===e?profiles.filter(e=>e&&e.baseURL):t&&t.baseURL?[t]:[]))
    .then(()=>{toast("Copied config");const b=$("jCopyBtn");if(b){b.classList.add("copied");setTimeout(()=>b.classList.remove("copied"),1100)}})
    .catch(()=>toast("Copy failed"))
}

/* Long conversations were rendered in full on every re-render: 100+ bubbles,
   each parsed as markdown, most of them scrolled out of sight. Only the most
   recent slice is built; older messages stay one click away. This is the
   single biggest win in the Chat pane on a slow machine. */
const PG_VISIBLE_MSGS=40;
let _pgShowAll=false;
function playgroundPaneHTML(e){
  const activeModel=playgroundCurrentModel(e),
        canChat=!!(e.id&&activeModel),
        o=e.convo||[],
        options=playgroundModelOptions(e),
        msgCount=o.length,
        lastMsg=o.length?o[o.length-1]:null,
        lastIsBot=lastMsg && lastMsg.role==='assistant' && !lastMsg.error;
  // If THIS key is currently streaming in the background, show its in-progress
  // message as a bot bubble that updates live.
  const liveStream = _smGet(e.id);
  let n="";
  n=e.id?
      canChat?
        o.length?(function(){
          // Only build the tail of a long conversation. Everything older is one
          // click away, so a 500-message chat costs the same as a short one.
          const hid=(_pgShowAll||o.length<=PG_VISIBLE_MSGS)?0:o.length-PG_VISIBLE_MSGS;
          const shown=hid?o.slice(hid):o;
          return (hid?'<button class="pg-more" id="pgShowAll">Show '+hid+' earlier message'+(hid>1?'s':'')+'</button>':'')
            +shown.map((msg,i)=>bubbleHTML(msg,hid+i,activeModel)).join("");
        })():
        '<div class="pg-empty">'
          +'<div class="pg-empty-circle" style="background:linear-gradient(135deg,#7c5cff22,#0095ff22);color:var(--blue)">'
          +  '<svg width="28" height="28" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.8" stroke-linecap="round" stroke-linejoin="round">'
          +    '<path d="M21 11.5a8.38 8.38 0 0 1-.9 3.8 8.5 8.5 0 0 1-7.6 4.7 8.38 8.38 0 0 1-3.8-.9L3 21l1.9-5.7a8.38 8.38 0 0 1-.9-3.8 8.5 8.5 0 0 1 4.7-7.6 8.38 8.38 0 0 1 3.8-.9h.5a8.48 8.48 0 0 1 8 8v.5z"/>'
          +  '</svg>'
          +'</div>'
          +'<div class="pg-empty-title">Start a conversation</div>'
          +'<div class="pg-empty-sub">Chatting with <b>'+esc(activeModel)+'</b> on <b>'+esc(e.name||"this key")+'</b>.<br>Press <kbd>Enter</kbd> to send, <kbd>Shift+Enter</kbd> for a new line.</div>'
          +'<div class="pg-sugg-row">'
            +'<button class="pg-sugg" data-sugg="Explain how async/await works in JavaScript, with one example">💡 Explain a concept</button>'
            +'<button class="pg-sugg" data-sugg="Write a Python function to merge two sorted lists">🐍 Write some code</button>'
            +'<button class="pg-sugg" data-sugg="Summarize quantum entanglement in 3 short bullets">📝 Summarize a topic</button>'
            +'<button class="pg-sugg" data-sugg="Help me debug: my code throws TypeError when input is null">🛠️ Help me debug</button>'
          +'</div>'
        +'</div>'
      :options.length
        ?'<div class="pg-empty">'
          +'<div class="pg-empty-circle" style="background:var(--green-soft);color:var(--green)">✓</div>'
          +'<div class="pg-empty-title">Pick a model to start</div>'
          +'<div class="pg-empty-sub">Choose a model from the dropdown above and start chatting right away.</div>'
        +'</div>'
        :'<div class="pg-empty">'
          +'<div class="pg-empty-circle" style="background:var(--well);color:var(--label-3)">○</div>'
          +'<div class="pg-empty-title">No models yet</div>'
          +'<div class="pg-empty-sub">Go to <b>Setup</b>, click <b>Fetch models</b>, then come back to chat.</div>'
        +'</div>'
    :'<div class="pg-empty">'
      +'<div class="pg-empty-circle" style="background:var(--blue-soft);color:var(--blue)">＋</div>'
      +'<div class="pg-empty-title">No key selected</div>'
      +'<div class="pg-empty-sub">Add and save a key in <b>Setup</b> to start chatting.</div>'
    +'</div>';
  // If we're re-rendering a key that has an in-flight stream, show its current
  // text in a bot bubble so the user can see progress after switching back.
  if(liveStream){
    const partial = liveStream.lastText || "";
    n += '<div class="bubble-row bot" id="pgLiveStreamBubble" data-key-id="'+esc(e.id)+'">'
        + '<div class="chat-avatar">'+esc(initialsOf(e.name||'AI'))+'</div>'
        + '<div class="bubble-wrap">'
        + '<div class="bubble-header"><span class="bubble-sender">'+esc(e.name||'Assistant')+'</span><span class="bubble-time" style="color:var(--orange);font-weight:600">● streaming…</span></div>'
        + '<div class="bubble md-rendered" data-live-stream="1" data-key-id="'+esc(e.id)+'">'+(partial ? esc(partial) : '<div class="typing-dots"><span></span><span></span><span></span></div>')+'</div>'
        + '</div></div>';
  }

  let a="";
  if(options.length) {
    const groups = getPlaygroundModelGroups(e);
    let optionsHtml = "";
    groups.selected.forEach(id => {
      optionsHtml += '<option value="'+esc(id)+'"'+(id===activeModel?" selected":"")+'>'+esc(id)+'</option>';
    });
    if (groups.selected.length > 0 && groups.others.length > 0) {
      optionsHtml += '<option disabled>────────────────────</option>';
    }
    groups.others.forEach(id => {
      optionsHtml += '<option value="'+esc(id)+'"'+(id===activeModel?" selected":"")+'>'+esc(id)+'</option>';
    });
    
    a='<div class="pg-model-select-wrap"><span class="pg-model-label">Model</span>'
      +'<select id="pgModelSelect" title="'+esc(activeModel||"")+'">'
      +optionsHtml
      +'</select></div>';
  }

  // Total approximate token count for the conversation. Helps users see when
  // they're getting close to a context limit.
  let totalChars = 0;
  for(const m of o) totalChars += (m.content||'').length;
  const tokenEst = Math.round(totalChars / 4);
  const statsHtml = msgCount>0
    ? '<span class="pg-msg-count" title="Approximate token count (chars / 4)">'+msgCount+' msg · ~'+tokenEst.toLocaleString()+' tok</span>'
    : '';

  const regenerateBtn = canChat && lastIsBot && !_smGet(e.id)
    ? '<button class="pg-icon-btn" id="regenerateBtn" title="Regenerate last reply" aria-label="Regenerate"><svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round" stroke-linejoin="round"><polyline points="23 4 23 10 17 10"/><path d="M20.49 15a9 9 0 1 1-2.12-9.36L23 10"/></svg></button>'
    : '';

  return'<div class="pg-wrap">'
    +'<div class="pg-topbar">'
      +'<div class="pg-topbar-left">'+a+'</div>'
      +'<div class="pg-topbar-right">'
        +statsHtml
        +regenerateBtn
        +'<button class="pg-icon-btn" id="copyConvoBtn" title="Copy conversation" aria-label="Copy conversation"><svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round" stroke-linejoin="round"><rect x="9" y="9" width="13" height="13" rx="2"/><path d="M5 15H4a2 2 0 0 1-2-2V4a2 2 0 0 1 2-2h9 a2 2 0 0 1 2 2v1"/></svg></button>'
        +'<button class="pg-icon-btn" id="clearPgBtn" title="Clear chat" aria-label="Clear chat"><svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round" stroke-linejoin="round"><polyline points="3 6 5 6 21 6"/><path d="M19 6v14a2 2 0 0 1-2 2H7a2 2 0 0 1-2-2V6m3 0V4a2 2 0 0 1 2-2h2a2 2 0 0 1 2 2v2"/></svg></button>'
      +'</div>'
    +'</div>'
    +(_smAny()?'<div class="pg-stream-banner show" id="pgStreamBanner"><span class="dot"></span><span>'+_smCount()+' chat'+( _smCount()>1?'s':'')+' streaming</span><button id="pgStopAllBtn">Stop all</button></div>':'')
    +'<div class="pg-log" id="pgLog">'+n+'</div>'
    +'<button class="pg-jump-pill" id="pgJumpPill" onclick="_pgScrollToBottom()">↓ new</button>'
    +'<div class="pg-composer-wrap">'
      +'<div class="pg-composer">'
        +'<textarea id="pgInput" rows="1" placeholder="'+(canChat?"Message "+esc(activeModel)+"…":options.length?"Type a message…":"Type a message…")+'"'+(canChat?"":" disabled")+'></textarea>'
        +'<button id="pgSend"'+(canChat?"":" disabled")+' aria-label="Send message" title="Send (Enter)">'
          +'<svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2.4" stroke-linecap="round" stroke-linejoin="round"><line x1="22" y1="2" x2="11" y2="13"/><polygon points="22 2 15 22 11 13 2 9 22 2"/></svg>'
        +'</button>'
        +'<button id="pgStop" aria-label="Stop generating" title="Stop generating"><svg width="10" height="10" viewBox="0 0 24 24" fill="currentColor"><rect x="4" y="4" width="16" height="16" rx="3"/></svg></button>'
      +'</div>'
      +'<div class="pg-composer-meta"><span class="pg-input-count" id="pgInputCount" style="display:none"></span><span class="pg-hint">Enter to send · Shift+Enter for new line</span></div>'
    +'</div>'
  +'</div>';
}

function sanitizeHtml(html){
  try{
    // Parse only inside a <template> so scripts/styles never execute in a live tree.
    var tpl=document.createElement('template');
    tpl.innerHTML=String(html==null?'':html);
    var root=tpl.content;
    var BAD={SCRIPT:1,IFRAME:1,OBJECT:1,EMBED:1,LINK:1,META:1,BASE:1,FORM:1,NOSCRIPT:1,STYLE:1,SVG:1,MATH:1,VIDEO:1,AUDIO:1,SOURCE:1,TRACK:1,BUTTON:1,SELECT:1,TEXTAREA:1,OPTION:1,DIALOG:1,MARQUEE:1};
    var URLA={href:1,src:1,xlink:1,'xlink:href':1,action:1,formaction:1,background:1,poster:1,cite:1};
    function badUrl(v){
      var s=String(v||'').replace(/[\u0000-\u0020]+/g,'').toLowerCase();
      return /^(javascript|vbscript|data):/.test(s) && !/^data:image\/(png|jpe?g|gif|webp|bmp)[;,]/i.test(s);
    }
    function dangerousStyle(v){
      var s=String(v||'');
      if(/expression\s*\(|@import|behavior\s*:|binding\s*:|javascript\s*:|vbscript\s*:/i.test(s))return true;
      if(/position\s*:\s*(fixed|sticky|absolute)/i.test(s))return true;
      if(/url\s*\(/i.test(s))return true;
      if(/pointer-events\s*:\s*none/i.test(s))return true;
      return false;
    }
    var walker=document.createTreeWalker(root,NodeFilter.SHOW_ELEMENT,null),kill=[],n;
    while((n=walker.nextNode())){
      var tag=n.tagName?n.tagName.toUpperCase():'';
      if(tag==='INPUT'){
        var typ=String(n.getAttribute('type')||'').toLowerCase();
        if(typ!=='checkbox' || !n.hasAttribute('disabled')){kill.push(n);continue;}
      }else if(BAD[tag]){kill.push(n);continue;}
      var attrs=n.attributes;
      for(var ai=attrs.length-1;ai>=0;ai--){
        var a=attrs[ai],name=a.name.toLowerCase();
        if(name.indexOf('on')===0){n.removeAttribute(a.name);continue;}
        if(name==='style'){
          if(dangerousStyle(a.value))n.removeAttribute(a.name);
          continue;
        }
        if(name==='class'){
          var cls=String(a.value||'').split(/\s+/).filter(function(c){
            c=c.trim(); if(!c)return false;
            if(/^(modal|btn|bubble|pg-|key-card|toast|banner|sidebar|detail|segmented)/i.test(c))return false;
            return true;
          }).join(' ');
          if(cls)n.setAttribute(a.name,cls); else n.removeAttribute(a.name);
          continue;
        }
        if((URLA[name]||name==='xlink:href')&&badUrl(a.value)){n.removeAttribute(a.name);continue;}
        if(name==='srcset'){
          var clean=String(a.value).split(',').filter(function(p){return !badUrl(p.trim().split(/\s+/)[0]);}).join(',');
          if(clean)n.setAttribute(a.name,clean); else n.removeAttribute(a.name);
        }
        if(name==='id' || name==='name'){n.removeAttribute(a.name);continue;}
      }
    }
    for(var ki=0;ki<kill.length;ki++){var k=kill[ki];if(k.parentNode)k.parentNode.removeChild(k);}
    var box=document.createElement('div');box.appendChild(root.cloneNode(true));
    return box.innerHTML;
  }catch(x){
    // Fail closed: never return raw HTML on sanitizer failure.
    try{return esc(String(html==null?'':html)).replace(/\n/g,'<br>')}catch(y){return ''}
  }
}
function highlightMarkdown(html){
  // Use a <template> fragment so intermediate HTML never attaches to a live document.
  let tpl=document.createElement('template');
  tpl.innerHTML=String(html==null?'':html);
  function walk(node){
    if(node.nodeType===3)node.nodeValue=node.nodeValue.replace(/==([^=]+)==/g,(_,text)=>'\u0001'+text+'\u0002');
    else if(node.nodeType===1&&node.tagName!=='CODE'&&node.tagName!=='PRE'&&node.childNodes)
      for(let i=0;i<node.childNodes.length;i++)walk(node.childNodes[i]);
  }
  walk(tpl.content);
  let box=document.createElement('div');
  box.appendChild(tpl.content.cloneNode(true));
  return box.innerHTML.replace(/\u0001([^]*?)\u0002/g,'<mark>$1</mark>')
}
function processTaskLists(html){return html.replace(/<li>\s*\[(x| )\]\s*/gi,(m,c)=>'<li class="task-item"><input type="checkbox" disabled'+(c.toLowerCase()==='x'?' checked':'')+'> ')}
function enhanceTypography(html){
  // Never rewrite inside code: "...args" and "1920x1080" must stay
  // copy-paste-valid. Odd indexes from the split are the code segments.
  return String(html||'').split(/(<pre[\s\S]*?<\/pre>|<code[\s\S]*?<\/code>)/i)
    .map((seg,i)=>i%2?seg:seg.replace(/(\d+)x(\d+)/g,'$1×$2').replace(/\.\.\./g,'…')).join('')
}
function preserveBlankLines(raw){
  // Fenced code must pass through untouched.
  const gap=m=>{
    let n=m.length-2;
    return '\n\n'+Array(n).fill('<p class="md-gap">&nbsp;</p>').join('\n\n')+'\n\n'
  };
  const parts=String(raw||'').split(/(```[\s\S]*?```|```[\s\S]*$|~~~[\s\S]*?~~~|~~~[\s\S]*$)/);
  for(let i=0;i<parts.length;i+=2)parts[i]=parts[i].replace(/\n{3,}/g,gap);
  return parts.join('')
}
function restoreBlankLinesInHtml(html){return String(html||'').replace(/&lt;p class=&quot;md-gap&quot;&gt;&amp;nbsp;&lt;\/p&gt;/g,'<p class="md-gap">&nbsp;</p>')}
function preserveMarkdownForTranslation(el){
  if(!el)return;
  function wrapParenthesizedLinks(root){
    Array.from(root.querySelectorAll('a')).forEach(a=>{
      if(a.closest&&a.closest('.bidi-citation'))return;
      let p=a.parentNode;if(!p)return;
      let prev=a.previousSibling,next=a.nextSibling;
      if(!prev||!next||prev.nodeType!==3||next.nodeType!==3)return;
      let pm=prev.nodeValue.match(/^(.*?)([ \t\r\n\u00a0]*)\([ \t\r\n\u00a0]*$/);
      let nm=next.nodeValue.match(/^[ \t\r\n\u00a0]*\)([\s\S]*)$/);
      if(!pm||!nm)return;
      prev.nodeValue=pm[1]+pm[2];next.nodeValue=nm[1];
      let span=document.createElement('span');
      span.className='bidi-citation';span.setAttribute('dir','auto');
      span.style.unicodeBidi='isolate';span.style.whiteSpace='nowrap';
      p.insertBefore(span,a);span.appendChild(document.createTextNode('( '));
      span.appendChild(a);span.appendChild(document.createTextNode(' )'));
    });
  }
  wrapParenthesizedLinks(el);
  el.querySelectorAll('pre,code,kbd,samp,var').forEach(node=>{node.classList.add('notranslate');node.setAttribute('translate','no');node.setAttribute('dir','ltr');node.style.unicodeBidi='isolate'});
  el.querySelectorAll('a,em,strong,i,b,u,mark,del,s,cite,abbr').forEach(node=>{node.setAttribute('dir','auto');node.style.unicodeBidi='isolate'});
  el.querySelectorAll('.bidi-citation').forEach(node=>{node.setAttribute('dir','auto');node.style.unicodeBidi='isolate';node.style.whiteSpace='nowrap'});
}
function applySmartRTL(el,isRTL){
  if(!el)return;
  preserveMarkdownForTranslation(el);
  const rtlChars="\u0590-\u05FF\u0600-\u06FF\u0700-\u074F\u0750-\u077F\u0780-\u07BF\u07C0-\u07FF\u0800-\u083F\u0840-\u085F\u08A0-\u08FF\uFB1D-\uFDFF\uFE70-\uFEFF";
  const rtlRe=new RegExp('['+rtlChars+']','g');
  const rtlOne=new RegExp('['+rtlChars+']');
  const strongRe=new RegExp('[A-Za-z'+rtlChars+']');
  function dirForText(text){
    const t=String(text||'').replace(/[\u200B\u200D\u2060\uFEFF]/g,'').trim();
    const r=(t.match(rtlRe)||[]).length,l=(t.match(/[A-Za-z]/g)||[]).length;
    if(!r)return'ltr';
    const first=t.match(strongRe);
    if(first&&rtlOne.test(first[0]))return'rtl';
    if(r>=l||r>=Math.max(12,l*0.8))return'rtl';
    return'auto'
  }
  function applyDir(node,dir){
    node.setAttribute('dir',dir);
    if(dir==='rtl'||dir==='auto'){node.setAttribute('lang','fa');node.style.fontFamily="'Vazirmatn',-apple-system,BlinkMacSystemFont,'Segoe UI',system-ui,sans-serif"}
    else{node.removeAttribute('lang');node.style.fontFamily=''}
  }
  const blocks=['p','h1','h2','h3','h4','h5','h6','blockquote','td','th','caption'];
  el.querySelectorAll(blocks.join(',')).forEach(elem=>applyDir(elem,dirForText(elem.textContent||'')));
  el.querySelectorAll('ul,ol').forEach(list=>applyDir(list,dirForText(list.textContent||'')));
  el.querySelectorAll('li').forEach(li=>{
    const list=li.closest('ul,ol');
    const childRTL=Array.from(li.children||[]).some(ch=>ch.getAttribute&&ch.getAttribute('dir')==='rtl');
    const d=dirForText(li.textContent||'');
    if(childRTL||(list&&list.getAttribute('dir')==='rtl')||d==='rtl')applyDir(li,'rtl');
    else if(d==='auto')applyDir(li,'auto');
    else applyDir(li,'ltr');
  });
  el.querySelectorAll('a,em,strong,i,b,u,mark,del,s,cite,abbr').forEach(n=>{n.setAttribute('dir','auto');n.style.unicodeBidi='isolate'});
  el.querySelectorAll('pre,code,kbd,samp,var').forEach(e=>{e.classList.add('notranslate');e.setAttribute('translate','no');e.setAttribute('dir','ltr');e.style.unicodeBidi='isolate'});
}
function applyPasteRTL(text,root){
  if(!root)return;
  // applySmartRTL below runs preserveMarkdownForTranslation as its first step,
  // so calling it here too walked every bubble's DOM twice per repaint.
  var hasRTL=/[֐-׿؀-ۿ܀-ݏݐ-ݿހ-޿߀-߿ࠀ-࠿ࡀ-࡟ࢠ-ࣿיִ-﷿ﹰ-﻿]/.test(text||'');
  applySmartRTL(root,hasRTL);
  var rtlN=(String(text||'').match(/[֐-׿؀-ۿ܀-ݏݐ-ݿހ-޿߀-߿ࠀ-࠿ࡀ-࡟ࢠ-ࣿיִ-﷿ﹰ-﻿]/g)||[]).length;
  var ltrN=(String(text||'').match(/[A-Za-z]/g)||[]).length;
  if(rtlN>0&&rtlN>=ltrN){
    root.setAttribute('dir','rtl');
    if(/[؀-ۿݐ-ݿࢠ-ࣿﭐ-﷿ﹰ-﻿]/.test(text))root.setAttribute('lang','fa');
    else root.removeAttribute('lang');
  }else{
    root.setAttribute('dir','ltr');
    root.setAttribute('lang','en');
  }
}
function stripReasoning(text){
  let s=String(text??"");
  if(!s||s.indexOf("<")<0)return s;
  const NAMES="think|thinking|thought|thoughts|reasoning|reason|reflection|scratchpad|analysis";
  const closed=new RegExp("<("+NAMES+")\\b[^>]*>[\\s\\S]*?<\\/\\1\\s*>","gi");
  const open=new RegExp("<("+NAMES+")\\b[^>]*>","i");
  const seg=s.split(/(```[\s\S]*?```|~~~[\s\S]*?~~~)/g);
  let cut=-1;
  for(let k=0;k<seg.length;k+=2){
    seg[k]=seg[k].replace(closed,"");
    if(cut<0){
      const m=seg[k].match(open);
      if(m){seg[k]=seg[k].slice(0,m.index);cut=k}
    }
  }
  if(cut>=0)seg.length=cut+1;
  return seg.join("").replace(/^\s+/,"")
}
function renderMarkdown(e){
  if(!e)return'';
  try{
    if(typeof marked==='undefined')return esc(e).replace(/\n/g,'<br>');
    let html=marked.parse(preserveBlankLines(String(e||'')),{breaks:true,gfm:true,silent:true});
    // Sanitize immediately after Markdown parsing, before any further string/DOM work.
    html=sanitizeHtml(html);
    html=restoreBlankLinesInHtml(html);
    html=highlightMarkdown(html);
    html=processTaskLists(html);
    html=enhanceTypography(html);
    // Re-sanitize after transforms that may reintroduce markup, then inject trusted UI chrome.
    html=sanitizeHtml(html);
    // Copy buttons are app-controlled (not model content) and must come after sanitize.
    html = injectCodeCopyButtons(html);
    return html
  }catch(x){
    return esc(e).replace(/\n/g,'<br>')
  }
}
/* Rendering one message costs a Markdown parse, two sanitiser passes and a
   TreeWalker. A conversation re-render used to pay that for every message, every
   time. Message text never changes once stored, so the result is memoised.
   Small LRU: bounded memory, and the entries that matter are the visible ones. */
const _mdCache=new Map(),_MD_CACHE_MAX=80,_MD_CACHE_MAX_LEN=24000;
function renderMarkdownCached(text){
  const key=String(text??"");
  if(!key)return renderMarkdown(key);
  if(key.length>_MD_CACHE_MAX_LEN)return renderMarkdown(key);
  if(_mdCache.has(key)){
    const hit=_mdCache.get(key);
    _mdCache.delete(key);_mdCache.set(key,hit); // move to most-recent
    return hit;
  }
  const html=renderMarkdown(key);
  _mdCache.set(key,html);
  if(_mdCache.size>_MD_CACHE_MAX)_mdCache.delete(_mdCache.keys().next().value);
  return html;
}
function injectCodeCopyButtons(html){
  if(!html || html.indexOf('<pre>') < 0) return html;
  return html.replace(/<pre>([\s\S]*?)<\/pre>/g, function(m, code){
    return '<pre><button class="code-copy" onclick="copyCodeBlock(this)" aria-label="Copy code">'
      + '<svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round" stroke-linejoin="round"><rect x="9" y="9" width="13" height="13" rx="2"/><path d="M5 15H4a2 2 0 0 1-2-2V4a2 2 0 0 1 2-2h9 a2 2 0 0 1 2 2v1"/></svg>'
      + '<span>Copy</span></button>' + code + '</pre>';
  });
}
function copyCodeBlock(btn){
  if(!btn) return;
  const pre = btn.parentNode; if(!pre) return;
  // Clone and drop the button so its label can't leak into copied code.
  let code = "";
  try{
    const dup = pre.cloneNode(true);
    const b = dup.querySelector(".code-copy");
    if(b) b.remove();
    code = (dup.textContent || "").replace(/\s+$/, "");
  }catch(_){
    code = (pre.textContent || "").replace(/^\s*Copy\s*/, "").replace(/\s*$/, "");
  }
  clip(code).then(function(){
    btn.classList.add('copied');
    const span = btn.querySelector('span');
    const oldText = span ? span.textContent : '';
    if(span) span.textContent = 'Copied';
    setTimeout(function(){
      btn.classList.remove('copied');
      if(span) span.textContent = oldText || 'Copy';
    }, 1200);
  }).catch(()=>toast('Copy failed'));
}
function playgroundApplyMarkdown(el,text){
  if(!el)return;
  el.classList.add('md-rendered');
  el.innerHTML=renderMarkdown(text);
  try{applyPasteRTL(text,el)}catch(x){}
}
function playgroundEnhanceBubbles(convo){
  document.querySelectorAll('#pgLog .bubble[data-md-idx]').forEach(node=>{
    const idx=+node.dataset.mdIdx,msg=convo&&convo[idx];
    if(!msg)return;
    try{applyPasteRTL(msg.content||'',node)}catch(x){}
  })
}

/* Build the row of actions under a message bubble (copy + edit). */
function bubbleActionsHTML(e, t){
  if(e.error){
    // Errors are dead ends without this: offer a one-tap retry of the prompt
    // that failed. regenerateAt() already handles assistant-role entries.
    return '<div class="bubble-actions">'
      + '<button class="bubble-action" title="Try again" onclick="regenerateAt('+t+')">'
      +   '<svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round" stroke-linejoin="round"><polyline points="23 4 23 10 17 10"/><path d="M20.49 15a9 9 0 1 1-2.12-9.36L23 10"/></svg>'
      +   '<span>Retry</span>'
      + '</button></div>';
  }
  let h = '<div class="bubble-actions">'
        + '<button class="bubble-action" title="Copy" onclick="copyBubbleText(this.closest(\'.bubble-wrap\').querySelector(\'.bubble\'))">'
        +   '<svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round" stroke-linejoin="round"><rect x="9" y="9" width="13" height="13" rx="2"/><path d="M5 15H4a2 2 0 0 1-2-2V4a2 2 0 0 1 2-2h9 a2 2 0 0 1 2 2v1"/></svg>'
        +   '<span>Copy</span>'
        + '</button>';
  if(e.role === 'user'){
    h += '<button class="bubble-action" title="Edit & re-send" onclick="editUserMessage('+t+')">'
       +   '<svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round" stroke-linejoin="round"><path d="M11 4H4a2 2 0 0 0-2 2v14a2 2 0 0 0 2 2h14a2 2 0 0 0 2-2v-7"/><path d="M18.5 2.5a2.121 2.121 0 0 1 3 3L12 15l-4 1 1-4 9.5-9.5z"/></svg>'
       +   '<span>Edit</span>'
       + '</button>';
  } else {
    h += '<button class="bubble-action" title="Try again" onclick="regenerateAt('+t+')">'
       +   '<svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round" stroke-linejoin="round"><polyline points="23 4 23 10 17 10"/><path d="M20.49 15a9 9 0 1 1-2.12-9.36L23 10"/></svg>'
       +   '<span>Retry</span>'
       + '</button>';
  }
  h += '</div>';
  return h;
}
function bubbleHTML(e,t,activeModel){
  const o=activeProfile()||{name:"AI"},
        n="user"===e.role?"U":initialsOf(o.name),
        s="user"===e.role,
        a=s?esc(e.content).replace(/\n/g,"<br>"):renderMarkdownCached(e.content),
        i=s?"":" md-rendered",
        d=' data-md-idx="'+t+'"',
        time=e.ts?timeAgo(e.ts):"now",
        sender=s?"You":(o.name||"Assistant"),
        shownModel=!s?String(e.model||activeModel||""):"",
        modelTag=shownModel?'<span class="bubble-model">'+esc(shownModel)+'</span>':'';
  return'<div class="bubble-row '+(s?"user":"bot")+'"'+(e.ts?(' data-ts="'+e.ts+'"'):'')+'>'
    +'<div class="chat-avatar">'+(s?"U":esc(n))+'</div>'
    +'<div class="bubble-wrap">'
    +'<div class="bubble-header"><span class="bubble-sender">'+esc(sender)+'</span>'+modelTag+'<span class="bubble-time" title="'+new Date(e.ts||Date.now()).toLocaleString()+'">'+esc(time)+'</span></div>'
    +'<div class="bubble'+(e.error?" error":"")+i+'"'+d+' ondblclick="copyBubbleText(this)">'+a+"</div>"
    +bubbleActionsHTML(e, t)
    +'</div></div>'
}

function positionSegThumb(){
  const e=$("segmented");if(!e)return;
  const t=$("segThumb"),o=e.querySelector(".tab-btn.active");
  if(!o||!t)return;
  t.style.width=o.offsetWidth+"px";
  t.style.transform="translateX("+o.offsetLeft+"px)"
}

function wireDetailEvents(e){
  const t=$("segmented");
  t&&t.querySelectorAll(".tab-btn").forEach(e=>e.onclick=()=>{
    if(e.dataset.tab===activeTab)return;
    if("setup"===activeTab&&"setup"!==e.dataset.tab&&formIsDirty()){
      const saved=upsertFromForm();
      if(!saved)return; // stay on Setup when URL is missing
      // A save can rename the key or change its status pill, so the header
      // needs rebuilding too — this is the one case that still does a full render.
      activeTab=e.dataset.tab;
      const p=activeProfile();
      if(p){p._tab=activeTab;saveProfiles()}
      return void renderDetail();
    }
    switchTab(e.dataset.tab)
  });

  const o=$("emptyAddBtn");
  if(o)o.onclick=newKey;

  if("setup"===activeTab){
    renderProviderChips();
    const t=$("fName");
    if(t){
      const e=$("fBaseUrl").value.trim();
      t.dataset.forUrl=e;
      const o=t.value.trim();
      nameIsAuto=isRecognizedAutoName(o,e);
      t.addEventListener("input",()=>{nameIsAuto=!t.value.trim()})
    }
    $("fBaseUrl").addEventListener("input",()=>onUrlInput());
    $("fApiKey").addEventListener("keydown",e=>{"Enter"===e.key&&(e.preventDefault(),testAndSave(!0))});
    $("fApiKey").addEventListener("input",()=>{maybeAutoDetectProvider()});
    $("fApiKey").addEventListener("paste",()=>setTimeout(()=>{maybeAutoDetectProvider();maybeJumpToExisting()},0));
    $("fBaseUrl").addEventListener("keydown",e=>{"Enter"===e.key&&(e.preventDefault(),$("fApiKey").focus())});
    $("keyCopy").onclick=()=>{
      const keyVal = $("fApiKey").value.trim();
      if(keyVal){
        copyText(keyVal, "API key copied");
      } else {
        toast("No API key to copy");
      }
    };
    $("testBtn").onclick=()=>testAndSave(!0);
    const o=$("fetchModelsBtn");o&&(o.onclick=()=>testAndSave(!1));
    const n=$("saveOnlyBtn");n&&(n.onclick=saveOnly);
    const s=$("deleteBtn");s&&(s.onclick=deleteActiveKey);
    onUrlInput(!0);
    document.querySelectorAll(".mini-copy[data-ep]").forEach(t=>t.onclick=()=>{
      const o=endpointsOf(e.baseURL);
      copyText({base:o.base,models:o.models,chat:o.chat}[t.dataset.ep],"Copied")
    });
    const a=$("modelSearch");
    a&&a.addEventListener("input",applySetupModelFilter);
    document.querySelectorAll("[data-model-bulk]").forEach(btn=>btn.onclick=()=>bulkModels(e.id,btn.dataset.modelBulk));
    document.querySelectorAll("#modelScroll .model-pill").forEach(pill=>pill.onclick=ev=>{
      const id=String(pill.dataset.id||""),action=ev.target.closest&&ev.target.closest("[data-model-action]");
      if(action&&action.dataset.modelAction==="copy")copyModelId(id);
      else togglePillEnabled(e.id,id)
    });
  } else if("playground"===activeTab) {
    const showAll=$("pgShowAll");
    if(showAll)showAll.onclick=()=>{
      _pgShowAll=true;
      const log=$("pgLog"),keep=log?log.scrollHeight-log.scrollTop:0;
      switchTab("playground",true);
      // Keep the reading position steady instead of jumping to the top.
      const l2=$("pgLog");if(l2)l2.scrollTop=Math.max(0,l2.scrollHeight-keep);
    };
    const t=$("pgInput");
    if(t){
      t.addEventListener("input",()=>{
        t.style.height="auto",t.style.height=Math.min(t.scrollHeight,PG_INPUT_MAX_H)+"px";
        // `v` is hoisted here on purpose: the counter block's TDZ would bite.
        const v = t.value;
        // Update token/char counter
        const counter = $("pgInputCount");
        if(counter){
          if(!v){ counter.textContent = ""; counter.style.display = "none"; }
          else{
            const tok = _estimateTokens(v);
            counter.textContent = v.length + " chars · ~" + tok + " tok";
            counter.style.display = "";
          }
        }
        // An empty composer has nothing to send; grey the button like any chat app.
        const sendBtn = $("pgSend");
        if(sendBtn && !t.disabled) sendBtn.disabled = !v.trim();
        // Save draft so user doesn't lose it on reload
        try{ sessionStorage.setItem("janus_draft_"+activeId, v); }catch(_){}
      });
      t.addEventListener("keydown",e=>{
        // While an IME is composing, Enter confirms the composition — it must
        // never send the message. 229 covers older engines without isComposing.
        if("Enter"===e.key&&(e.isComposing||229===e.keyCode))return;
        // Ctrl/Cmd+Enter sends too, for people who expect the chat-app default.
        if("Enter"===e.key&&(e.ctrlKey||e.metaKey)){e.preventDefault();pgSend();return}
        if("Enter"===e.key&&!e.shiftKey){e.preventDefault();pgSend();return}
        // Empty composer + Up = pull back the last thing you sent, like a shell.
        if("ArrowUp"===e.key&&!e.shiftKey&&!t.value){
          const prof=activeProfile(),convo=prof&&prof.convo||[];
          for(let idx=convo.length-1;idx>=0;idx--){
            if(convo[idx]&&"user"===convo[idx].role){
              e.preventDefault();
              t.value=convo[idx].content||"";
              t.style.height="auto";t.style.height=Math.min(t.scrollHeight,PG_INPUT_MAX_H)+"px";
              try{t.setSelectionRange(t.value.length,t.value.length)}catch(_){}
              t.dispatchEvent(new Event("input"));
              break;
            }
          }
        }
      });
      // Restore draft on initial wire
      try{
        const draft = sessionStorage.getItem("janus_draft_"+activeId);
        if(draft && !t.value){ t.value = draft; t.dispatchEvent(new Event("input")); }
      }catch(_){}
      if(!t.disabled&&window.matchMedia&&window.matchMedia("(hover: hover)").matches)
        try{t.focus({preventScroll:!0})}catch{t.focus()}
    }
    const o=$("pgSend");o&&(o.onclick=pgSend);
    if(o&&t&&!t.disabled)o.disabled=!t.value.trim();
    const n=$("pgStop");n&&(n.onclick=pgStop);
    const s=$("clearPgBtn");s&&(s.onclick=clearPg);
    const cb=$("copyConvoBtn");cb&&(cb.onclick=copyConversation);
    const regen=$("regenerateBtn");regen&&(regen.onclick=regenerateLast);
    const stopAll=$("pgStopAllBtn");stopAll&&(stopAll.onclick=pgStopAll);
    // Toggle composer border when this key is streaming
    const composer=document.querySelector(".pg-composer");
    if(composer) composer.classList.toggle("is-streaming", !!_smGet(e.id));
    document.querySelectorAll(".pg-sugg").forEach(b=>b.onclick=ev=>{
      const v=b.getAttribute("data-sugg");
      const inp=$("pgInput");
      if(inp){inp.value=v;inp.focus();inp.dispatchEvent(new Event("input"));}
    });
    const a=$("pgModelSelect");
    a&&(a.onchange=t=>{
      const o=t.target.value;
      e.chatModel=o;t.target.title=o;saveProfiles();updateKeyCardModel(e);
      // Don't fully re-render while THIS key is streaming (would wipe the in-progress bubble)
      if(!_smGet(e.id)) renderDetail();
      toast("Now using: "+o)
    });
    const i=$("pgLog");
    if(i){
      // Don't yank the view to the bottom here — renderDetail and switchTab
      // decide when to scroll. Derive the auto-scroll state from where the log
      // actually is, and restore the "↓ N new" pill if it was showing.
      window._pgAutoScroll=i.scrollHeight-i.scrollTop-i.clientHeight<80;
      if(window._pgAutoScroll)window._pgNewCount=0;
      _pgUpdateJumpPill();
      if(!i._pgScrollBound){
        i._pgScrollBound = true;
        i.addEventListener('scroll', _pgScrollListener, {passive:true});
      }
    }
    playgroundEnhanceBubbles(e.convo||[])
  }
}

function renderProviderChips(){
  const e=$("fBaseUrl")?.value?.trim().replace(/\/+$/,"");
  $("providerRow").innerHTML=PROVIDERS.map((t,o)=>'<button class="chip'+(t.baseURL&&t.baseURL===e?" active":"")+'" data-i="'+o+'">'+esc(t.name)+"</button>").join("");
  $("providerRow").querySelectorAll(".chip").forEach(e=>e.onclick=()=>pickProvider(+e.dataset.i))
}
function pickProvider(e){
  const t=PROVIDERS[e],o=$("fName"),
        n=isAutoName(o.value.trim(),o.dataset.forUrl||"");
  $("fBaseUrl").value=t.baseURL;
  if(n){o.value=deriveName(t.baseURL);o.dataset.forUrl=t.baseURL;nameIsAuto=!0}
  onUrlInput();$("fApiKey").focus()
}

function onUrlInput(e){
  const t=$("fBaseUrl").value.trim(),n=$("fName");
  if(n&&!e&&isAutoName(n.value.trim(),n.dataset.forUrl||"")){
    const e=deriveName(t);
    n.value=e;n.dataset.forUrl=t;nameIsAuto=!0
  }
  e||renderProviderChips();
}

function readForm(){
  const e=$("fBaseUrl").value.trim(),
        t=e?analyzeUrl(e):null,
        o=t&&!t.invalid?t.base:e.replace(/\/+$/,"");
  const keyRaw=$("fApiKey").value.trim();
  const active=activeProfile();
  let apiKey=keyRaw, apiKeyEnv="";
  // Keep {env:VAR} placeholders instead of stripping them to empty strings.
  if(/^\{env:[^}]+\}$/i.test(keyRaw)){
    apiKeyEnv=keyRaw; apiKey="";
  }else if(!keyRaw && active && active.apiKeyEnv){
    apiKeyEnv=String(active.apiKeyEnv); apiKey="";
  }else{
    apiKey=keyRaw; apiKeyEnv="";
  }
  return{name:$("fName").value.trim(),baseURL:o,apiKey:apiKey,apiKeyEnv:apiKeyEnv}
}

function toggleKeyDisabled(id){
  const p=profiles.find(t=>t.id===id);
  if(!p)return;
  p.disabled=!p.disabled;
  moveProfileForDisabledState(id);
  saveProfiles();renderKeyList();
  if(activeId===id)renderDetail();
  toast(p.disabled?"API disabled":"API enabled")
}

function upsertFromForm(){
  const e=readForm();
  if(!e.baseURL)return setConnStatus("Add a URL first.","err"),null;
  let t=activeId?profiles.find(e=>e.id===activeId):null;
  if(!t){
    t={id:uid(),name:"",baseURL:"",apiKey:"",apiKeyEnv:"",providerId:"",chatModel:"",models:[],enabledModels:[],modelsSelectionExplicit:true,lastTest:null,convo:[],disabled:false};
    profiles.unshift(t)
  }
  t.name=e.name||deriveName(e.baseURL)||providerNameFor(e.baseURL);
  const urlChanged=!!t.baseURL&&t.baseURL!==e.baseURL,keyChanged=t.apiKey!==e.apiKey||(t.apiKeyEnv||"")!==(e.apiKeyEnv||"");
  if(urlChanged){
    t.models=[];t.enabledModels=[];t.modelsSelectionExplicit=true;t.chatModel="";
    t.providerId=""
  }
  if(urlChanged||keyChanged)t.lastTest=null;
  t.baseURL=e.baseURL;t.apiKey=e.apiKey;t.apiKeyEnv=e.apiKeyEnv||"";
  t.convo||(t.convo=[]);
  if(isAnthropicURL(t.baseURL)||/^sk-ant-/i.test(t.apiKey||""))t.kind="anthropic";
  else if("anthropic"===t.kind)delete t.kind;
  activeId=t.id;draft=null;saveActive();saveProfiles();
  const o=profiles.find(e=>e.id!==t.id&&e.baseURL===t.baseURL&&e.apiKey===t.apiKey&&(e.apiKeyEnv||"")===(t.apiKeyEnv||""));
  if(o)toast('Same as "'+o.name+'" — they merge on export');
  else if(t.apiKey){
    const e=profiles.find(e=>e.id!==t.id&&e.apiKey===t.apiKey&&e.baseURL!==t.baseURL);
    e&&toast('⚠︎ Same key also on "'+e.name+'"')
  }
  return t
}

function saveOnly(){
  const r=upsertFromForm();
  r&&(renderKeyList(),renderDetail(),toast("Saved"))
}
function deleteActiveKey(){
  const e=profiles.find(e=>e.id===activeId);
  if(!e) return;
  if(!confirm('Delete "'+e.name+'"? This cannot be undone.')) return;
  // Abort any in-flight stream for this key
  const info = _smGet(e.id);
  if(info && info.abortCtrl) try{ info.abortCtrl.abort(); }catch(_){}
  _smDel(e.id);
  profiles=profiles.filter(t=>t.id!==e.id);
  // Destructive: write through immediately so a queued frame cannot be lost.
  saveProfilesNow();
  activeId=null;
  draft=blankProfile();
  saveActive();
  renderKeyList();
  renderDetail();
  toast("Deleted");
}

function ocProviderId(e,t){
  // Prefer a stored/imported providerId so re-export preserves original keys
  // like "--special-id" instead of rewriting them from the display name.
  let o=String(e&&e.providerId||"").trim();
  if(o){
    // Normalize lightly but preserve leading "--" and original casing intent via lowercasing only non-leading.
    if(!o.startsWith("--")){
      o=o.replace(/^-+/,"");
      o=o.toLowerCase().replace(/[^a-z0-9]+/g,"-").replace(/^-+|-+$/g,"");
      o=o?"--"+o:"--provider";
    }
  }else{
    const n=hostOf(e.baseURL||""),
          s=PROVIDERS.find(t=>t.baseURL&&t.baseURL===e.baseURL);
    o=isAnthropicProfile(e)?"anthropic":s&&"Custom"!==s.name?s.name:e.name?e.name:n;
    o=String(o).toLowerCase().replace(/[^a-z0-9]+/g,"-").replace(/^-+|-+$/g,"");
    if(!o)o="provider";
    // The provider ID is the JSON key under "provider". Always prefix that
    // actual ID with "--"; model IDs inside the provider remain unchanged.
    o="--"+o;
  }
  let a=o,i=2;
  if(t){for(;t.has(a);)a=o+"-"+i++;t.add(a)}
  // Remember the final ID on the profile for stable future exports.
  if(e)e.providerId=a;
  return a
}
function ocEnabledModels(e){return effectiveEnabledModels(e)}
function ocProviderBlock(e){
  const t=endpointsOf(e.baseURL||""),
        o=ocEnabledModels(e),
        n={};
  for(const e of o)n[e]={name:e};
  const s=e.name||providerNameFor(e.baseURL)||"Provider";
  const exportKey=e.apiKeyEnv||e.apiKey||"";
  if(isAnthropicProfile(e)){
    const o={};
    if(exportKey)o.apiKey=exportKey;
    if(!/^https?:\/\/api\.anthropic\.com\/?v?1?\/?$/i.test(e.baseURL||""))o.baseURL=t.base;
    return{npm:"@ai-sdk/anthropic",name:s,options:o,models:n}
  }
  const a={baseURL:t.base};
  if(exportKey)a.apiKey=exportKey;
  return{npm:"@ai-sdk/openai-compatible",name:s,options:a,models:n}
}
function mergeForExport(e){
  const t=new Map;
  for(const o of e){
    if(!o||!o.baseURL)continue;
    const e=String(o.baseURL).replace(/\/+$/,"")+"|"+(o.apiKey||"")+"|"+(o.apiKeyEnv||"");
    let n=t.get(e);
    if(n){
      n._mergedFrom++;
      if((o.name||"").length>(n.name||"").length)n.name=o.name;
      if(!n.providerId&&o.providerId)n.providerId=o.providerId;
      if(!n.apiKeyEnv&&o.apiKeyEnv)n.apiKeyEnv=o.apiKeyEnv;
    }else{
      n={name:o.name,baseURL:o.baseURL,apiKey:o.apiKey||"",apiKeyEnv:o.apiKeyEnv||"",providerId:o.providerId||"",kind:o.kind,models:[],enabledModels:[],modelsSelectionExplicit:true,_mergedFrom:1,disabled:true};
      t.set(e,n)
    }
    const s=new Set(n.models.map(e=>e.id));
    for(const e of o.models||[])e&&e.id&&!s.has(e.id)&&(n.models.push({id:e.id,name:e.name||e.id,fromConfig:!!e.fromConfig}),s.add(e.id));
    const selected=new Set(n.enabledModels||[]);
    ocEnabledModels(o).forEach(id=>selected.add(id));n.enabledModels=Array.from(selected);
    if(!o.disabled)n.disabled=false
  }
  return Array.from(t.values())
}
function buildOpenCodeConfig(e){
  const t=mergeForExport(e),o={},n=new Set,disabledProviders=[],migratedIds=[];
  let a=0;
  for(const e of t){
    if(!e||!e.baseURL)continue;
    e._mergedFrom>1&&(a+=e._mergedFrom-1);
    const hadStored=!!String(e.providerId||"").trim();
    const t=ocProviderId(e,n);
    if(!hadStored)migratedIds.push(t);
    o[t]=ocProviderBlock(e);
    if(e.disabled){disabledProviders.push(t)}
  }
  const i={$schema:"https://opencode.ai/config.json"};
  i.provider=o;
  if(disabledProviders.length>0)i.disabled_providers=disabledProviders;
  return"// opencode config — generated by Janus (opencode config editor)\n// Place at ~/.config/opencode/opencode.jsonc\n"
    +(a?"// "+a+" duplicate key(s) auto-merged.\n":"")
    +(disabledProviders.length?"// Disabled providers: "+disabledProviders.join(", ")+"\n":"")
    
    +JSON.stringify(i,null,2)+"\n"
}
function openCodeConfig(e){return e?buildOpenCodeConfig([e]):""}
function getModelConfigText(e){
  if(!e)return"";
  const t=e.name||"Untitled",
        o=endpointsOf(e.baseURL||""),
        n=o.base,s=o.chat,
        a=e.apiKey||e.apiKeyEnv||"YOUR_API_KEY",
        i=effectiveEnabledModels(e)[0]||e.models?.[0]?.id||"MODEL_ID",
        l=(e.models||[]).map(e=>e.id).filter(e=>e&&e!==i).slice(0,8),
        r=l.length?l.map(e=>`\`${e}\``).join(", "):"";
  return`**${t}**  \nURL: \`${n}\`  \nEndpoint: \`${s}\`  \nAPI Key: \`${a}\`  \nModel: \`${i}\``+(r?`  \n\nAlso available: ${r}`:"")
}
function copyModelConfig(e,t){
  t&&t.stopPropagation();
  const o=e?profiles.find(t=>t.id===e):activeProfile();
  o?clip(getModelConfigText(o)).then(()=>toast("Summary copied")).catch(()=>toast("Copy failed")):toast("Enter or select a key first")
}
function copyOpenCode(e,t){
  t&&t.stopPropagation();
  const o=e?profiles.find(t=>t.id===e):activeProfile();
  o&&o.baseURL?clip(openCodeConfig(o)).then(()=>toast("OpenCode config copied")).catch(()=>toast("Copy failed")):toast("Enter or select a key first")
}
async function runModelsTest(e,sig){
  const t=performance.now();
  if(isAnthropicProfile(e)){
    const models=await anthropicListModels(e,sig);
    const latency=Math.round(performance.now()-t);
    const fallback=!!(models&&models._fallback);
    const http=fallback?(models._http||404):200;
    return{models:models,latency:latency,http:http,fallback:fallback};
  }
  const o=await fetchWithTimeout(endpointsOf(e.baseURL).models,{method:"GET",headers:headers(sendKey(e)),...(sig?{signal:sig}:{})},2e4),
        n=Math.round(performance.now()-t);
  if(!o.ok){const e=await readErrDetail(o),t=new Error(explainError(o.status,e));throw t.http=o.status,t.latency=n,t}
  const s=await o.json();
  return{models:(Array.isArray(s)?s:s.data||s.models||[]).map(e=>({id:String("string"==typeof e?e:e.id||e.name||e.model||"")})).filter(e=>e.id).sort((e,t)=>e.id.localeCompare(t.id)),latency:n,http:o.status,fallback:false}
}
async function runChatProbe(e,t,sig){
  const o=performance.now();
  if(isAnthropicProfile(e)){
    const n=await anthropicPing(e,t,sig),s=Math.round(performance.now()-o);
    if(!n.ok){const e=await readErrDetail(n),t=new Error(explainError(n.status,e));throw t.http=n.status,t.latency=s,t}
    if(!await resServesJson(n)){const x=new Error("The endpoint answered HTTP 200, but sent a web page, not an API reply. The URL probably points at a web UI — it usually ends in /v1.");throw x.http=200,x}
    return{latency:s,http:n.status}
  }
  function candidateChatUrls(base){
    try{
      const u=new URL(base);
      const origin=u.origin;
      const path=u.pathname.replace(/\/+$/,"");
      const bases=[base];
      const add=b=>{b=b.replace(/\/+$/,""); if(!bases.includes(b)) bases.push(b)};
      add(origin+path);
      if(!/\/v\d+(\/|$)/.test(path)){
        add(origin+path+"/v1");
        if(path) add(origin+"/v1");
      }
      add(origin);
      const endpoints=[];
      for(const b of bases){
        endpoints.push(b+"/chat/completions");
        endpoints.push(b+"/v1/chat/completions");
      }
      return [...new Set(endpoints)];
    }catch{ return [endpointsOf(e.baseURL).chat]; }
  }
  const urls = candidateChatUrls(e.baseURL);
  let lastErr=null;
  for(const chatUrl of urls){
    const tryOnce = async (tokKey)=>{
      const n={model:t,messages:[{role:"user",content:"Reply with the single word: ok"}],stream:!1};
      n[tokKey]=16;
      return fetchWithTimeout(chatUrl,{method:"POST",headers:headers(sendKey(e)),body:JSON.stringify(n),...(sig?{signal:sig}:{})},15000)
    };
    try{
      let s = await tryOnce("max_tokens");
      if(s.status===404)continue;
      if(s.status===400){
        const errTxt = await readErrDetail(s.clone?s.clone():s);
        if(/max_tokens/i.test(errTxt)){
          s = await tryOnce("max_completion_tokens");
        }
      }
      const a=Math.round(performance.now()-o);
      if(!s.ok){
        const errTxt = await readErrDetail(s);
        if(s.status===404) continue;
        const err = new Error(explainError(s.status, errTxt) + "\nTried: " + chatUrl);
        err.http=s.status; err.latency=a; throw err;
      }
      // 200+HTML is a page, not the API; only JSON proves a real endpoint.
      if(!await resServesJson(s)){
        const err=new Error("The chat URL answered HTTP 200, but sent a web page, not an API reply ("+chatUrl+"). The URL probably points at a web UI — it usually ends in /v1.");
        err.http=200;err.latency=a;throw err;
      }
      return{latency:a,http:s.status,url:chatUrl}
    }catch(err){
      if(err.http===404) continue;
      lastErr = err;
      if(err.name==="TimeoutError" || err instanceof TypeError) continue;
      break;
    }
  }
  if(lastErr) throw lastErr;
  const err = new Error("Chat endpoint not found. Tried:\n• " + urls.slice(0,6).join("\n• ") + (urls.length>6?"\n…":""));
  err.http=404; throw err;
}

async function testAndSave(e){
  const t=upsertFromForm();if(!t)return;
  // Track in-flight tests globally so they survive tab/key switches
  if(!window._inFlightTests) window._inFlightTests = new Map();
  if(window._inFlightTests.has(t.id)) {
    toast("Test already running for this key");
    return;
  }
  const inflight = { keyId: t.id, kind: e ? 'test' : 'fetch', startedAt: Date.now() };
  window._inFlightTests.set(t.id, inflight);
  const finishInflight = () => { try{ window._inFlightTests.delete(t.id); }catch(_){ } };
  renderKeyList();
  const o=$(e?"testBtn":"fetchModelsBtn");
  const s=$("testBtn"),a=$("fetchModelsBtn");
  s&&(s.disabled=!0);a&&(a.disabled=!0);
  o&&(o.innerHTML='<span class="spinner"></span> '+(e?"Testing":"Fetching models"));
  setConnStatus("");
  const i=$("testMetrics");i&&(i.innerHTML="");
  markRowTesting(t.id,!0);
  let l="",r="info";
  const d={ok:!1,http:null,latency:null,modelCount:0,chatOk:null,chatLatency:null,error:"",at:Date.now()};
  try{
    if(e){ syncProfileModels(t);
      // Walk the enabled models in order and stop at the first one that answers.
      const enabled=effectiveEnabledModels(t),
            candidates=enabled.length?enabled:(t.models||[]).map(m=>m&&m.id).filter(Boolean);
      if(!candidates.length)throw new Error("No model available. Click 'Fetch models' first, or enable a model.");
      let probe=null,used="",failures=[],lastErr=null;
      for(let ci=0;ci<candidates.length;ci++){
        const cand=candidates[ci];
        o&&(o.innerHTML='<span class="spinner"></span> Testing'+(candidates.length>1?" "+(ci+1)+"/"+candidates.length:""));
        setConnStatus("Trying "+cand+"…","info");
        try{probe=await runChatProbe(t,cand);used=cand;break}
        catch(err){lastErr=err;failures.push(cand+": "+(err&&err.message||"failed"))}
      }
      if(!probe){
        const err=new Error(failures.length>1?"No model worked — "+failures.length+" tried.\n"+failures.join("\n"):(failures[0]||"Test failed"));
        err.http=lastErr&&lastErr.http||null;err.latency=lastErr&&lastErr.latency||null;
        throw err
      }
      d.ok=!0;d.http=probe.http;d.latency=probe.latency;d.chatOk=!0;d.chatLatency=probe.latency;
      d.modelCount=(t.models||[]).length;
      t.lastTest=d;
      l='Key works — "'+used+'" replied'+(failures.length?" · "+failures.length+" model"+(1===failures.length?"":"s")+" failed first":"");
      r="ok"
    }else{
      const n=analyzeUrl(t.baseURL);
      if(n&&!n.invalid&&(n.candidates.length>1||n.base!==t.baseURL))
        try{
          const e=await resolveBase(t.baseURL,sendKey(t),e=>setConnStatus(e,"info"));
          if(e.base!==t.baseURL){t.baseURL=e.base;const o=$("fBaseUrl");o&&(o.value=e.base),toast("URL fixed: "+e.base)}
        }catch(e){
          if(e.resolvedBase){t.baseURL=e.resolvedBase;const o=$("fBaseUrl");o&&(o.value=e.resolvedBase),saveProfiles()}
          throw e
        }
      const s=await runModelsTest(t);
      t.models=mergeFetchedModels(t,s.models);syncProfileModels(t);d.http=s.http;d.latency=s.latency;d.modelCount=s.models.length;d.ok=!s.fallback;d.fallback=!!s.fallback;
      Array.isArray(t.enabledModels)||(t.enabledModels=[]);
      t.lastTest=d;
      if(s.fallback){
        l="Models endpoint unavailable (HTTP "+(s.http||"?")+"). Showing built-in list — key not verified.";
        r="info";
      }else{
        l="Key works · "+s.models.length+" model"+(1===s.models.length?"":"s")+" available";
        r="ok";
      }
    }
  }catch(e){
    d.ok=!1;
    d.http=e.http||null;d.latency=e.latency||null;
    d.error="TimeoutError"===e.name?e.message:e instanceof TypeError?explainError(null,null,e):isJsonSyntaxError(e)?describeJsonSyntaxError():e.message;
    t.lastTest=d;l="Didn't work.\n"+d.error;r="err"
  }finally{
    finishInflight();
    saveProfiles();markRowTesting(t.id,!1);renderKeyList();
    // Only re-render detail if this is still the active key. If user switched away, leave it.
    if(activeId===t.id){
      renderDetail();setConnStatus(l,r);showMetrics(d);
      const t=$("testBtn"),a=$("fetchModelsBtn");
      t&&(t.innerHTML="Test");a&&(a.innerHTML="Fetch models");
      t&&(t.disabled=!1);a&&(a.disabled=!1);
    } else {
      // Just show a toast so user knows test finished while they were on another page
      toast((d.ok?"Test passed: ":"Test failed: ")+ (t.name||"key"));
    }
  }
}

function showMetrics(e){
  const t=$("testMetrics");if(!t)return;
  let o='<div class="metric-chip"><b>Status</b><span class="'+(e.ok?"good":"bad")+'">'+(e.ok?"Works":"Failed")+"</span></div>";
  e.http&&(o+='<div class="metric-chip"><b>HTTP</b> '+esc(String(e.http))+"</div>");
  o+='<div class="metric-chip"><b>Models</b> '+esc(String(e.modelCount||0))+"</div>";
  !0===e.chatOk&&(o+='<div class="metric-chip"><b>Chat</b><span class="good">Works</span></div>');
  !1===e.chatOk&&(o+='<div class="metric-chip"><b>Chat</b><span class="bad">Failed</span></div>');
  t.innerHTML=o
}
function setConnStatus(e,t){
  const o=$("connStatus");
  o&&(e?(o.textContent=e,o.className="banner show "+(t||"info")):o.classList.remove("show"))
}
function markRowTesting(e,t){
  const o=document.querySelector('.key-card[data-id="'+e+'"] .status-dot');
  o&&o.classList.toggle("testing",t)
}

async function testAll(){
  if(!profiles.length)return void toast("No keys yet");
  // While a run is in flight this same button is "Stop" — clicking aborts.
  if(window._testAllRunning){
    if(window._testAllAbort)window._testAllAbort.abort(new DOMException("Stopped by user","AbortError"));
    return;
  }
  const e=$("testAllBtn");
  const origLabel = e.innerHTML;
  window._testAllRunning = true;
  const abortCtl=new AbortController();
  window._testAllAbort=abortCtl;
  const sig=abortCtl.signal;
  if(!window._inFlightTests) window._inFlightTests = new Map();
  const refreshBtn = () => {
    const b = $("testAllBtn");
    if(!b) return;
    if(window._testAllRunning){
      // Keep the button CLICKABLE so it can stop the run (was disabled before).
      b.innerHTML='<svg viewBox="0 0 24 24" fill="currentColor" stroke="none"><rect x="6" y="6" width="12" height="12" rx="2"/></svg> Stop';
      b.disabled = false;
    } else {
      b.innerHTML = origLabel;
      b.disabled = false;
    }
  };
  refreshBtn();
  let o=0,n=0,skipped=0,stopped=false;
  const aborted=x=>sig.aborted||(x&&x.name==="AbortError");
  for(const e of profiles){
    if(sig.aborted){stopped=true;break}
    if(e.disabled){skipped++;continue}
    if(_smGet(e.id)){skipped++;continue} // skip keys currently streaming a chat
    // Mark this key as in-flight so UI shows it correctly
    window._inFlightTests.set(e.id, { keyId: e.id, kind: 'fetch', startedAt: Date.now() });
    if(activeId===e.id) renderDetail();
    markRowTesting(e.id,!0);
    const t={ok:!1,http:null,latency:null,modelCount:0,chatOk:null,chatLatency:null,error:"",at:Date.now()};
    try{
      const urlInfo=analyzeUrl(e.baseURL);
      if(urlInfo&&!urlInfo.invalid&&(urlInfo.candidates.length>1||urlInfo.base!==e.baseURL))
        try{const t=await resolveBase(e.baseURL,sendKey(e),null,sig);t.base!==e.baseURL&&(e.baseURL=t.base)}
        catch(t){if(aborted(t))throw t;t.resolvedBase&&(e.baseURL=t.resolvedBase)}
      const s=await runModelsTest(e,sig);
      e.models=mergeFetchedModels(e,s.models);syncProfileModels(e);
      t.http=s.http;t.latency=s.latency;t.modelCount=s.models.length;t.fallback=!!s.fallback;
      // Also verify Chat — listing alone can pass with a bad key. Stop at the first model that answers.
      const enabled=effectiveEnabledModels(e),
            candidates=enabled.length?enabled:(e.models||[]).map(m=>m&&m.id).filter(Boolean);
      if(candidates.length && !s.fallback){
        let probe=null,chatErr=null,tried=0;
        for(const cand of candidates){
          tried++;
          try{probe=await runChatProbe(e,cand,sig);chatErr=null;break}
          catch(err){if(aborted(err))throw err;chatErr=err}
        }
        if(probe){
          t.chatOk=!0;t.chatLatency=probe.latency;t.ok=!0;o++;
        }else{
          t.chatOk=!1;t.ok=!1;
          t.error=(tried>1?tried+" models tried — ":"")+(chatErr instanceof TypeError?explainError(null,null,chatErr):isJsonSyntaxError(chatErr)?describeJsonSyntaxError():(chatErr&&chatErr.message)||"chat failed");
          t.http=(chatErr&&chatErr.http)||t.http;n++;
        }
      }else if(s.fallback){
        t.ok=!1;t.chatOk=null;t.error="Models list is a local fallback; chat not verified";n++;
      }else{
        t.ok=!0;o++;
      }
    }catch(e){
      if(aborted(e)){stopped=true;window._inFlightTests.delete(e.id);markRowTesting(e.id,!1);saveProfiles();renderKeyList();break}
      t.error=e instanceof TypeError?explainError(null,null,e):isJsonSyntaxError(e)?describeJsonSyntaxError():e.message;
      t.http=e.http||null;n++
    }
    e.lastTest=t;markRowTesting(e.id,!1);saveProfiles();renderKeyList();
    // Clear in-flight and re-render detail
    window._inFlightTests.delete(e.id);
    if(activeId===e.id) renderDetail();
  }
  window._testAllRunning = false;
  window._testAllAbort=null;
  refreshBtn();
  if(activeId) renderDetail();
  toast((stopped?"Stopped — ":"")+o+" work, "+n+" failed"+(skipped?", "+skipped+" skipped":""))
}

async function pgSend(){
  const e=activeProfile(),sel=$("pgModelSelect"),modelId=playgroundCurrentModel(e,sel&&sel.value);
  if(!e||!e.id||!modelId)return;
  // Multi-stream: only block if THIS exact key is already streaming, not any key.
  if(_smGet(e.id)){toast("Already chatting on this key");return;}

  // Track chat selection separately so Chat cannot force an excluded model into export default.
  if(e.chatModel!==modelId){e.chatModel=modelId;saveProfiles();updateKeyCardModel(e);}
  const t=$("pgInput"),o=t.value.trim();
  if(!o)return;
  e.convo||(e.convo=[]);
  e.convo.push({role:"user",content:o,ts:Date.now()});
  saveProfiles();
  t.value="";t.style.height="auto";
  // Clear the saved draft for this key now that the message was sent
  try{ sessionStorage.removeItem("janus_draft_"+e.id); }catch(_){}
  const counter = $("pgInputCount"); if(counter){ counter.textContent = ""; counter.style.display = "none"; }
  const n=$("pgLog");
  n.innerHTML=e.convo.map((msg,idx)=>bubbleHTML(msg,idx,modelId)).join("");
  playgroundEnhanceBubbles(e.convo||[]);
  n.scrollTop=n.scrollHeight;
  const s=document.createElement("div");
  s.className="bubble-row bot typing-row";
  s.innerHTML='<div class="chat-avatar">'+esc(initialsOf(e.name||'AI'))+'</div>'
    +'<div class="bubble-wrap"><div class="bubble-header"><span class="bubble-sender">'+esc(e.name||'Assistant')+'</span><span class="bubble-model">'+esc(modelId)+'</span></div>'
    +'<div class="bubble"><div class="typing-dots"><span></span><span></span><span></span></div></div></div>';
  n.appendChild(s);n.scrollTop=n.scrollHeight;
  const myAbort=new AbortController;
  const info={abortCtrl:myAbort,typingEl:s,keyId:e.id,lastText:"",bubbleEl:null,rafId:0,startedAt:Date.now(),done:false};
  _smSet(e.id,info);
  updateSendStopBtn();refreshSidebarStreaming();
  const a={model:modelId,messages:[{role:"system",content:SYS_PROMPT},...e.convo.filter(e=>e&&e.content&&!e.error).slice(-40).map(e=>({role:e.role,content:e.content}))],stream:!0};
  let i="",l=null,r=null,d=0,lastPaintAt=0,paintGap=90;
  const _now=()=>(typeof performance!=="undefined"&&performance.now)?performance.now():Date.now();
  const p=()=>{const log=$("pgLog");return!log||log.scrollHeight-log.scrollTop-log.clientHeight<60},
        u=()=>{
          d=0;lastPaintAt=Date.now();
          if(!_smGet(e.id))return;
          const vis=stripReasoning(i).replace(/<[a-zA-Z]*$/,"");
          info.lastText=vis;
          if(activeId!==e.id)return;
          // Skip painting while the pane is hidden; switchTab re-renders on return.
          if("playground"!==activeTab)return;
          f();
          if(!r)return;
          const wasPinned=p(),t0=_now();
          try{playgroundApplyMarkdown(r,vis||"…")}catch(_){r.textContent=vis||"…"}
          // Self-tuning paint gap: repaints stay under ~1/4 of the time budget.
          const cost=_now()-t0;
          paintGap=Math.min(700,Math.max(90,Math.round(cost*4)));
          if(wasPinned){const log=$("pgLog");log&&(log.scrollTop=log.scrollHeight);info.notedNew=false}
          // One streamed reply is ONE new message: without the flag this ran on
          // every repaint and the pill counted paint ticks ("↓ 40 new").
          else if(!info.notedNew){info.notedNew=true;_pgNoteNewIfScrolled();}
          // When r is already the live-stream bubble, the markdown was applied
          // just above — re-applying via updateLiveStreamBubble would parse the
          // same text twice per paint for nothing.
          if(!(r&&r.dataset&&r.dataset.liveStream))updateLiveStreamBubble(e.id,vis);
        },
        m=()=>{
          if(!_smGet(e.id)||d)return;
          // Nothing is visible in a hidden tab, so let the text accumulate and
          // paint once when it comes back rather than burning frames in the dark.
          if(typeof document!=="undefined"&&document.hidden){d=setTimeout(u,600);return}
          d=setTimeout(u,Math.max(0,paintGap-(Date.now()-lastPaintAt)))
        },
        f=()=>{if(activeId!==e.id)return;if(l&&l.isConnected&&r&&r.isConnected)return;const existing=document.querySelector('#pgLog [data-live-stream="1"]');if(existing&&existing.dataset.keyId===String(e.id)){r=existing;l=existing.closest(".bubble-row");return}const log=$("pgLog");if(!log)return;s&&s.remove();l=document.createElement("div");l.className="bubble-row bot";l.dataset.keyId=e.id;const avatar=document.createElement("div");avatar.className="chat-avatar",avatar.textContent=initialsOf(e.name||"AI");const wrap=document.createElement("div");wrap.className="bubble-wrap",r=document.createElement("div"),r.className="bubble",r.dataset.streamKeyId=e.id,r.setAttribute("ondblclick","copyBubbleText(this)");const copy=document.createElement("button");copy.className="bubble-copy",copy.title="Copy message",copy.setAttribute("onclick","copyBubbleText(this)"),copy.innerHTML='<svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round" stroke-linejoin="round"><rect x="9" y="9" width="13" height="13" rx="2"/><path d="M5 15H4a2 2 0 0 1-2-2V4a2 2 0 0 1 2-2h9 a2 2 0 0 1 2 2v1"/></svg>',wrap.appendChild(r),wrap.appendChild(copy),l.appendChild(avatar),l.appendChild(wrap),log.appendChild(l);info.bubbleEl=r};
  try{
    const t=isAnthropicProfile(e);let o,n,l;
    if(t){
      o=anthropicEndpoint(e,"messages");
      n=anthropicHeaders(sendKey(e));
      const t=a.messages.filter(e=>"system"!==e.role).map(e=>({role:"assistant"===e.role?"assistant":"user",content:String(e.content||"")})),
            s=(a.messages.find(e=>"system"===e.role)||{}).content||SYS_PROMPT;
      l=JSON.stringify({model:a.model,max_tokens:4096,system:s,messages:t,stream:!0})
    }else{
      o=endpointsOf(e.baseURL).chat;
      n=headers(sendKey(e));
      l=JSON.stringify(a)
    }
    let c=null, chatUrls = t ? [o] : (function(base){ try{ const u=new URL(base); const origin=u.origin; const path=u.pathname.replace(/\/+$/,""); const bases=[base]; const add=b=>{b=b.replace(/\/+$/,""); if(!bases.includes(b)) bases.push(b)}; add(origin+path); if(!/\/v\d+/.test(path)){ add(origin+path+"/v1"); if(path) add(origin+"/v1"); } add(origin); const eps=[]; for(const b of bases){ eps.push(b+"/chat/completions"); eps.push(b+"/v1/chat/completions"); } return [...new Set(eps)]; }catch{ return [o]; } })(e.baseURL);
    let lastErr=null,last404=null;
    for(const tryUrl of chatUrls){
      try{
        const resp = await fetch(tryUrl,{method:"POST",headers:n,body:l,signal:myAbort.signal});
        if(resp.status===404){
          // Keep only the most recent 404 so its status can still be reported,
          // and let go of the ones we're skipping past.
          if(last404&&last404.body){try{last404.body.cancel()}catch(_){}}
          last404=resp; lastErr=new Error("404 at "+tryUrl); continue;
        }
        c = resp; o = tryUrl; break;
      }catch(ex){ lastErr=ex; if(ex.name==="AbortError") throw ex; continue; }
    }
    if(!c && last404) c = last404;
    if(!c){ throw lastErr || new Error("No chat endpoint found"); }
    if(!c.ok){
      s.remove();
      // Error goes into convo: a transient bubble is wiped by the finally re-render.
      e.convo.push({role:"assistant",content:explainError(c.status,await readErrDetail(c)),error:true,ts:Date.now()});
      saveProfiles();
      if(activeId!==e.id) toast("Chat error on "+ (e.name||"key") +": HTTP "+c.status);
      throw new Error("HTTP "+c.status);
    }
    const u=c.headers.get("content-type")||"";
    if(u.includes("application/json")&&!u.includes("stream")){
      const responseData=await c.json();
      let text="";
      if(t)text=(responseData?.content||[]).map(part=>part?.text||"").join("");
      else{
        text=responseData?.choices?.[0]?.message?.content||"";
        Array.isArray(text)&&(text=text.map(part=>"string"==typeof part?part:part?.text||"").join(""))
      }
      i=stripReasoning(text);
      if(_smGet(e.id)){f();r&&playgroundApplyMarkdown(r,i)}
    }else if(c.body){
      const reader=c.body.getReader(),decoder=new TextDecoder("utf-8");let pending="";
      const s=e=>{
        for(let o of e){
          o=o.trim();
          if(!o||!o.startsWith("data:"))continue;
          const e=o.slice(5).trim();
          if(e&&"[DONE]"!==e)
            try{
              const o=JSON.parse(e);
              if(t){
                let e="";
                if("content_block_delta"===o.type){const t=o.delta||{};e=t.text||t.partial_json||""}
                else if("message_delta"===o.type)e=o.delta?.text||"";
                else if(o.delta&&"string"==typeof o.delta.text)e=o.delta.text;
                e&&(i+=e,m());
                continue
              }
              const n=o.choices?.[0];if(!n)continue;
              let s=n.delta?.content??n.message?.content??"";
              Array.isArray(s)&&(s=s.map(e=>"string"==typeof e?e:e?.text||"").join(""));
              s&&(i+=s,m())
            }catch{}
        }
      };
      for(;;){
        const{done,value}=await reader.read();
        if(done){pending+=decoder.decode();pending&&s(pending.replace(/\r/g,"").split("\n"));break}
        pending+=decoder.decode(value,{stream:!0});
        const lines=pending.replace(/\r/g,"").split("\n");
        pending=lines.pop()||"";s(lines);
        if(!_smGet(e.id))break
      }
    }else{
      const responseData=await c.json().catch(()=>null);
      let text=t?(responseData?.content||[]).map(part=>part?.text||"").join(""):responseData?.choices?.[0]?.message?.content||"";
      Array.isArray(text)&&(text=text.map(part=>"string"==typeof part?part:part?.text||"").join(""));
      i=stripReasoning(text);
      if(_smGet(e.id)){f();r&&playgroundApplyMarkdown(r,i||"(empty response)")}
    }
    i=stripReasoning(i);
    // 200 + non-API body would stream zero data: lines and vanish silently.
    if(!i&&u&&!/json|event-stream/i.test(u)){
      const kind=/html/i.test(u)?"a web page (text/html)":"plain text ("+u.split(";")[0]+")";
      throw new Error("The server answered HTTP 200, but sent "+kind+", not an API chat reply. The URL is probably a web UI, not the API endpoint — it usually ends in /v1.")
    }
    if(d&&(clearTimeout(d),d=0),_smGet(e.id)){f();r&&playgroundApplyMarkdown(r,i||"(empty response)");const e=$("pgLog");e&&p()&&(e.scrollTop=e.scrollHeight)}
    info.lastText=i;
    if(i){
      e.convo.push({role:"assistant",content:i,model:modelId,ts:Date.now()});
      if(!e.lastTest||!e.lastTest.ok){
        e.lastTest={ok:!0,http:200,latency:null,modelCount:(e.models||[]).length,chatOk:!0,chatLatency:null,error:"",at:Date.now()};
        renderKeyList()
      }
      saveProfiles();
    }
  }catch(t){
    d&&(clearTimeout(d),d=0);
    i=stripReasoning(i);
    s.remove();
    if("AbortError"===t.name){
      if(i){
        if(_smGet(e.id)){f();r&&playgroundApplyMarkdown(r,i)}
        e.convo.push({role:"assistant",content:i,model:modelId,ts:Date.now()});
        saveProfiles();
        if(activeId===e.id) toast("Stopped — partial reply saved");
      }else{
        if(l&&l.parentNode) l.remove();
      }
    }else{
      if(l&&l.parentNode) l.remove();
      // Dropped mid-stream: keep the partial reply, like the Stop button.
      if(i)e.convo.push({role:"assistant",content:i,model:modelId,ts:Date.now()});
      // HTTP errors were recorded into the convo above; record everything else
      // here too, since the finally re-render rebuilds the log from e.convo.
      if(!(t&&/^HTTP /.test(t.message)))
        e.convo.push({role:"assistant",content:t instanceof TypeError?explainError(null,null,t):isJsonSyntaxError(t)?describeJsonSyntaxError():"Error: "+t.message,error:true,ts:Date.now()});
      saveProfiles();
    }
  }finally{
    info.done=true;
    _smDel(e.id);
    removeLiveStreamBubble(e.id);
    if(activeId===e.id){
      renderDetail();
    } else if(i){
      // The reply finished on a key the user has navigated away from — say so,
      // otherwise it lands silently and they have no reason to go back.
      toast("Reply ready on "+(e.name||"another key"));
      renderKeyList();
    }
    updateSendStopBtn();
    refreshSidebarStreaming();
    if(activeId===e.id){
      const inp=$("pgInput");inp&&!inp.disabled&&inp.focus();
    }
  }
}

/* Auto-scroll state: when user scrolls up we pause auto-scroll, then show a
   "↓ N new" pill so they can jump back. Stops fighting the user mid-read.
   Stored on window so other code (and tests) can read it. */
window._pgAutoScroll = true;
window._pgNewCount = 0;
function _pgScrollListener(){
  const log = $("pgLog"); if(!log) return;
  const dist = log.scrollHeight - log.scrollTop - log.clientHeight;
  if(dist < 80){
    window._pgAutoScroll = true; window._pgNewCount = 0;
    const pill = $("pgJumpPill"); if(pill) pill.classList.remove("show");
  } else {
    window._pgAutoScroll = false;
  }
  _pgUpdateJumpPill();
}
function _pgUpdateJumpPill(){
  const pill = $("pgJumpPill"); if(!pill) return;
  if(window._pgNewCount > 0 && !window._pgAutoScroll){
    pill.classList.add("show");
    pill.textContent = "↓ " + window._pgNewCount + " new";
  } else {
    pill.classList.remove("show");
  }
}
function _pgNoteNewIfScrolled(){
  if(window._pgAutoScroll) return;
  window._pgNewCount++;
  _pgUpdateJumpPill();
}
function _pgScrollToBottom(){
  const log = $("pgLog"); if(!log) return;
  log.scrollTop = log.scrollHeight;
  window._pgAutoScroll = true; window._pgNewCount = 0;
  const pill = $("pgJumpPill"); if(pill) pill.classList.remove("show");
}

/* Approximate token count: most LLMs use ~4 chars per token. Good enough for a UI. */
function _estimateTokens(text){
  if(!text) return 0;
  return Math.max(1, Math.round(String(text).length / 4));
}
/* When the tab is hidden nothing on screen can change, so skip the periodic
   cosmetic refreshes entirely. This is what stops the app from "staying busy"
   in the background on a weak machine. */
function _uiVisible(){return typeof document==="undefined"||!document.hidden}
function updateSendStopBtn(){
  const e=activeProfile();
  const send=$("pgSend"),stop=$("pgStop");
  const streaming=_smGet(e&&e.id);
  if(send) send.style.display = streaming ? "none" : "flex";
  if(stop) stop.style.display = streaming ? "flex" : "none";
}

/* If a live stream is currently rendering and we're on its key, update the
   visible in-progress bubble. This is called from inside pgSend's update loop. */
function updateLiveStreamBubble(keyId,text){
  const el=document.querySelector('#pgLog [data-live-stream="1"]');
  if(!el||el.dataset.keyId!==String(keyId||""))return false;
  if(text)playgroundApplyMarkdown(el,text);
  else el.innerHTML='<div class="typing-dots"><span></span><span></span><span></span></div>';
  const log=$("pgLog");
  if(log){const pinned=log.scrollHeight-log.scrollTop-log.clientHeight<80;if(pinned)log.scrollTop=log.scrollHeight}
  return true
}

/* When a stream finishes, remove the live bubble (the final reply is
   now in e.convo and will be rendered next time). */
function removeLiveStreamBubble(keyId){
  const el=document.querySelector('#pgLog [data-live-stream="1"]');
  if(!el||el.dataset.keyId!==String(keyId||""))return;
  const row=el.closest(".bubble-row");if(row&&row.parentNode)row.parentNode.removeChild(row)
}

/* Update the sidebar to show which keys are currently streaming. */
function refreshSidebarStreaming(){
  const list=$("keyList");
  if(!list) return;
  const cards=list.querySelectorAll(".key-card");
  cards.forEach(card=>{
    const id=card.dataset.id;
    const isStream=!!_smGet(id);
    card.classList.toggle("is-streaming",isStream);
    const dot=card.querySelector(".status-dot");
    if(dot){
      // Always show "testing" while a chat is streaming on this key,
      // even if the dot already shows ok/err from a previous test.
      // The class is removed when the stream ends.
      if(isStream){
        dot.classList.add("testing");
      }else{
        dot.classList.remove("testing");
      }
    }
  });
}

function pgStop(){
  const e=activeProfile();
  if(!e) return;
  const info=_smGet(e.id);
  if(info && info.abortCtrl){ info.abortCtrl.abort(); }
}

/* Stop every running stream at once. */
function pgStopAll(){
  if(!window._streamingMap) return;
  // Copy keys first because abort triggers pgSend's finally which mutates the map
  const ids = Array.from(window._streamingMap.keys());
  for(const id of ids){
    const info = window._streamingMap.get(id);
    if(info && info.abortCtrl) try{ info.abortCtrl.abort(); }catch(_){}
    // Safety: if the abort path didn't run (eg stub in tests), ensure UI updates
    _smDel(id);
  }
  updateSendStopBtn();
  refreshSidebarStreaming();
  // Re-render to drop any live bubbles that didn't finish
  if(activeProfile()) renderDetail();
}
function clearPg(){
  const e=activeProfile();
  if(e){
    if(e.convo&&e.convo.length&&!confirm("Clear this chat?"))return;
    e.convo=[];saveProfiles();renderDetail()
  }
}

function copyConversation(){
  const e=activeProfile();
  if(!e||!e.convo||!e.convo.length)return void toast("Nothing to copy");
  const text=e.convo.map(m=>{
    const role=m.role==="user"?"You":(e.name||"Assistant");
    return"**"+role+":**\n"+m.content;
  }).join("\n\n---\n\n");
  const title="# "+(e.name||"Chat")+"\n\n";
  clip(title+text).then(()=>toast("Copied "+e.convo.length+" message"+(e.convo.length===1?"":"s"))).catch(()=>toast("Copy failed"));
}

async function regenerateLast(){
  const e=activeProfile();
  if(!e) return;
  // Only block if THIS key is currently streaming, not any other
  if(_smGet(e.id)) return void toast("Wait for current reply to finish");
  if(!e.convo||!e.convo.length)return;
  const last=e.convo[e.convo.length-1];
  if(!last||last.role!=="assistant")return void toast("Nothing to regenerate");
  // Remove the assistant reply and temporarily remove its user prompt so
  // pgSend can add that prompt exactly once instead of duplicating it.
  e.convo.pop();
  const prev=e.convo[e.convo.length-1];
  if(prev&&prev.role==="user"){
    const prompt=prev.content||"";
    e.convo.pop();
    saveProfiles();
    renderDetail();
    const inp=$("pgInput");
    if(inp){
      inp.value=prompt;
      inp.focus();
    }
    setTimeout(()=>pgSend(),100);
  } else {
    saveProfiles();
    renderDetail();
    toast("Removed last reply");
  }
}

/* Edit a user message at a given index: remove it and everything after,
   put its content back in the composer for editing + re-sending. */
function editUserMessage(idx){
  const e = activeProfile();
  if(!e || !e.convo || !e.convo[idx]) return;
  if(e.convo[idx].role !== 'user') return;
  if(_smGet(e.id)) return void toast("Wait for the current reply to finish");
  const msg = e.convo[idx];
  // Remove this message and everything after it
  e.convo = e.convo.slice(0, idx);
  saveProfiles();
  renderDetail();
  // Put content back in composer
  const inp = $("pgInput");
  if(inp){
    inp.value = msg.content || '';
    inp.focus();
    inp.dispatchEvent(new Event("input"));
    try{ inp.setSelectionRange(inp.value.length, inp.value.length); }catch(_){}
  }
  toast("Edit & press Enter to re-send");
}

/* Retry a specific assistant message: remove that message and everything
   after, then resend the user message that came before it. */
function regenerateAt(idx){
  const e = activeProfile();
  if(!e || !e.convo || !e.convo[idx]) return;
  if(e.convo[idx].role !== 'assistant') return;
  if(_smGet(e.id)) return void toast("Wait for the current reply to finish");
  // Find the user message just before this assistant message
  let userIdx = -1;
  for(let i = idx - 1; i >= 0; i--){
    if(e.convo[i].role === 'user'){ userIdx = i; break; }
  }
  if(userIdx < 0) return void toast("No user message to retry from");
  // Remove the original prompt and everything after it. pgSend will add the
  // prompt back once, then generate a replacement assistant reply.
  const prompt=e.convo[userIdx].content||"";
  e.convo=e.convo.slice(0,userIdx);
  saveProfiles();
  renderDetail();
  setTimeout(function(){
    const inp=$("pgInput");
    if(inp){inp.value=prompt;inp.focus()}
    pgSend();
  },80);
}

function parseJsonc(e){
  let t=String(e||"");
  t=t.replace(/^\uFEFF/,"");
  let o="",n=0,s=t.length,a=!1,i="",esc=!1;
  for(;n<s;){
    const e=t[n],l=t[n+1];
    if(a){o+=e;esc?esc=!1:"\\"===e?esc=!0:e===i&&(a=!1);n++}
    else if('"'!==e&&"'"!==e){
      if("/"!==e||"/"!==l){
        if("/"!==e||"*"!==l){o+=e;n++}
        else{for(n+=2;n<s&&("*"!==t[n]||"/"!==t[n+1]);)n++;n+=2}
      }else for(n+=2;n<s&&"\n"!==t[n];)n++
    }else a=!0,i=e,o+=e,n++
  }
  // Remove trailing commas only outside strings.
  let cleaned="",inString=!1,quote="",escaped=!1;
  for(let x=0;x<o.length;x++){
    const ch=o[x];
    if(inString){
      cleaned+=ch;
      if(escaped)escaped=!1;
      else if(ch==="\\")escaped=!0;
      else if(ch===quote)inString=!1;
      continue
    }
    if(ch==='"'||ch==="'"){inString=!0;quote=ch;cleaned+=ch;continue}
    if(ch===","){
      let y=x+1;while(y<o.length&&/\s/.test(o[y]))y++;
      if(o[y]==="}"||o[y]==="]")continue
    }
    cleaned+=ch
  }
  return JSON.parse(cleaned)
}

function resolveEnv(e){
  // Return structured value: keep env placeholders for re-export, empty runtime key.
  if("string"!=typeof e)return{apiKey:e||"",apiKeyEnv:""};
  const s=String(e);
  const m=s.match(/^\{env:([^}]+)\}$/i);
  if(m)return{apiKey:"",apiKeyEnv:s};
  // Mixed strings with env tokens: strip for runtime use, but do not invent a placeholder.
  if(/\{env:[^}]+\}/.test(s))return{apiKey:s.replace(/\{env:[^}]+\}/g,""),apiKeyEnv:""};
  return{apiKey:s,apiKeyEnv:""};
}
function ocConfigToProfiles(e){
  const t=[];
  if(!e||"object"!=typeof e)return t;
  const o=e.provider||{},n="string"==typeof e.model?e.model:"",
        disSet=new Set(Array.isArray(e.disabled_providers)?e.disabled_providers:[]);
  for(const e of Object.keys(o)){
    const s=o[e]||{},a=s.options||{},
          i=String(s.npm||""),
          l=/@ai-sdk\/anthropic/i.test(i)||"anthropic"===e;
    let r=String(a.baseURL||a.base_url||"").replace(/\/+$/,"");
    if(!r&&l)r="https://api.anthropic.com/v1";
    if(!r)continue;
    const keyInfo=resolveEnv(a.apiKey||a.api_key||a.apikey||""),
          c=s.models||{};
    const u=modelListFromAny(c);
    let p=u.map(e=>e.id);
    let m="";
    if(n){const t=n.indexOf("/");t>-1&&n.slice(0,t)===e&&(m=n.slice(t+1))}
    if(m&&!p.includes(m)){p.unshift(m);u.unshift({id:m,fromConfig:true})}
    // Preserve original provider key (e.g. "--special-id") separately from display name.
    t.push({name:s.name||e,providerId:e,baseURL:r,apiKey:keyInfo.apiKey,apiKeyEnv:keyInfo.apiKeyEnv,models:u,enabledModels:p.slice(),modelsSelectionExplicit:true,kind:l?"anthropic":void 0,disabled:disSet.has(e)})
  }
  return t
}

function exportProfiles(){
  const e=profiles.filter(e=>e&&e.baseURL);
  if(!e.length)return void toast("No keys to export");
  const t=buildOpenCodeConfig(e),o=new Blob([t],{type:"application/json"}),
        n=document.createElement("a");
  n.href=URL.createObjectURL(o);n.download="opencode.jsonc";
  document.body.appendChild(n);n.click();
  setTimeout(function(){try{URL.revokeObjectURL(n.href)}catch(_){ } try{n.remove()}catch(_){ }}, 2000);
  let s=0;
  try{s=Object.keys(parseJsonc(t).provider).length}catch{}
  toast("Downloaded · "+s+" key"+(1===s?"":"s")+" · contains your API keys")
}


// Hermes Agent export (modern providers mapping)
function hermesYamlStr(e){
  return "\""+String(null==e?"":e)
    .replace(/\\/g,"\\\\").replace(/"/g,"\\\"")
    .replace(/\r/g,"\\r").replace(/\n/g,"\\n").replace(/\t/g,"\\t")+"\""
}
function hermesEnabledModels(e){
  const enabled=effectiveEnabledModels(e);
  if(e&&e.modelsSelectionExplicit===true)return enabled;
  return enabled.length===1?enabled:[]
}
function prepareHermesProfiles(list){
  const prepared=[];
  for(const p of list||[]){
    if(!p||!p.baseURL||p.disabled)continue;
    const selected=hermesEnabledModels(p);
    if(!selected.length)continue;
    const names=new Map((p.models||[]).filter(Boolean).map(m=>[String(m.id||""),String(m.name||m.id||"")]));
    prepared.push({...p,disabled:false,modelsSelectionExplicit:true,
      enabledModels:selected.slice(),models:selected.map(id=>({id:id,name:names.get(id)||id,fromConfig:true}))})
  }
  return prepared
}
function buildHermesConfig(e){
  const merged=mergeForExport(prepareHermesProfiles(e)),entries=[],usedSlugs=new Set;
  let active=null;
  for(const p of merged){
    if(!p||!p.baseURL||p.disabled)continue;
    const envMatch=String(p.apiKeyEnv||"").match(/^\{env:([A-Za-z_][A-Za-z0-9_]*)\}$/),
          env=envMatch?envMatch[1]:"",
          inline=env?"":String(p.apiKey||p.apiKeyEnv||""),
          models=effectiveEnabledModels(p);
    if(!models.length)continue;
    const display=String(p.name||hostOf(p.baseURL)||"provider"),
          baseSlug=display.trim().toLowerCase().replace(/[^a-z0-9_-]+/g,"-").replace(/^-+|-+$/g,"")||"provider";
    let hslug=baseSlug,suffix=2;
    while(usedSlugs.has(hslug))hslug=baseSlug+"-"+suffix++;
    usedSlugs.add(hslug);
    const ent={hslug:hslug,display:display,url:endpointsOf(p.baseURL||"").base,
               models:models,apiKey:inline,keyEnv:env,
               apiMode:isAnthropicProfile(p)?"anthropic_messages":"",
               model:models[0]};
    entries.push(ent);
    if(!active&&ent.model)active=ent
  }
  const chosen=active||entries[0]||null;
  const L=[];
  L.push("# Hermes Agent configuration — generated by Janus (opencode config editor)");
  L.push("# Windows: C:\\Users\\USER\\AppData\\Local\\hermes\\config.yaml");
  L.push("# Linux/macOS: ~/.hermes/config.yaml");
  L.push("");
  if(chosen){
    L.push("model:");
    L.push("  provider: "+hermesYamlStr("custom:"+chosen.hslug))
  }else{
    L.push("# model:");
    L.push("#   provider: \"custom:provider\"")
  }
  L.push("");
  L.push("providers:");
  for(const e of entries){
    L.push("  "+hermesYamlStr(e.hslug)+":");
    L.push("    name: "+hermesYamlStr(e.display));
    L.push("    api: "+hermesYamlStr(e.url));
    if(e.apiKey)L.push("    api_key: "+hermesYamlStr(e.apiKey));
    else if(e.keyEnv)L.push("    key_env: "+e.keyEnv);
    L.push("    discover_models: false");
    if(e.models.length){
      L.push("    models:");
      for(const m of e.models)L.push("      "+hermesYamlStr(m)+": {}")
    }
    if(e.apiMode)L.push("    transport: "+e.apiMode);
    L.push("")
  }
  L.push("# MCP servers — this editor manages providers only, so no mcp_servers entries were exported.");
  L.push("# Docs: https://hermes-agent.nousresearch.com/docs/user-guide/features/mcp");
  L.push("# Example (uncomment and adapt to add servers manually):");
  L.push("# mcp_servers:");
  L.push("#   time:");
  L.push("#     command: uvx");
  L.push("#     args: [\"mcp-server-time\"]");
  L.push("#   notion:");
  L.push("#     url: https://mcp.notion.com/mcp");
  L.push("");
  return L.join("\n")
}
function exportHermesProfiles(){
  const e=prepareHermesProfiles(profiles),count=mergeForExport(e).length;
  if(!count)return void toast("No enabled APIs with enabled models to export");
  const t=buildHermesConfig(e),o=new Blob([t],{type:"text/yaml"}),
        n=document.createElement("a");
  n.href=URL.createObjectURL(o);n.download="config.yaml";
  document.body.appendChild(n);n.click();
  setTimeout(function(){try{URL.revokeObjectURL(n.href)}catch(_){ } try{n.remove()}catch(_){ }}, 2000);
  toast("Downloaded config.yaml · "+count+" enabled API"+(1===count?"":"s")+" · Windows: C:\\Users\\USER\\AppData\\Local\\hermes")
}

function importProfiles(){
  const e=document.createElement("input");
  e.type="file";e.accept=".json,.jsonc,application/json,text/plain";
  e.onchange=async e=>{
    const t=e.target.files[0];
    if(t)try{
      const e=await t.text();
      let o;
      try{o=parseJsonc(e)}catch{return void toast("Bad JSON file")}
      let n=[];
      if(o&&o.provider)n=ocConfigToProfiles(o);
      else if(Array.isArray(o))n=o;
      else if(Array.isArray(o.profiles))n=o.profiles;
      if(!n.length)return void toast("No keys in that file");
      const s=n.map(e=>{
        if(!e||!e.baseURL)return null;
        const t=String(e.baseURL).replace(/\/+$/,""),
              o=e.apiKey||"",
              n=profiles.find(e=>e.baseURL===t&&e.apiKey===o),
              s=modelListFromAny(e.models).length;
        return{name:e.name||deriveName(t)||providerNameFor(t),baseURL:t,apiKey:o,modelCount:s,action:n?"update":"add",raw:e}
      }).filter(Boolean);
      if(!s.length)return void toast("Nothing to import");
      openImportDiffModal(s)
    }catch{toast("Couldn't read that file")}
  };
  e.click()
}

function applyImportPlan(e){
  let t=0,o=0,n=null;
  const imported=[],touched=new Set;
  for(const s of e){
    if(s.skip)continue;
    const e=s.raw,a=s.baseURL,
          i={id:uid(),name:e.name||deriveName(a)||providerNameFor(a),baseURL:a,apiKey:e.apiKey||"",apiKeyEnv:e.apiKeyEnv||"",providerId:e.providerId||"",chatModel:e.chatModel||"",models:modelListFromAny(e.models),enabledModels:Array.isArray(e.enabledModels)?e.enabledModels.slice():modelListFromAny(e.models).map(m=>m.id),modelsSelectionExplicit:e.modelsSelectionExplicit===true||(Array.isArray(e.enabledModels)&&e.enabledModels.length>0),kind:e.kind||(isAnthropicURL(a)?"anthropic":void 0),lastTest:e.lastTest||null,convo:Array.isArray(e.convo)?e.convo:[],disabled:!!e.disabled},
          _=syncProfileModels(i),
          l=profiles.find(e=>e.baseURL===i.baseURL&&e.apiKey===i.apiKey&&(e.apiKeyEnv||"")===(i.apiKeyEnv||""));
    if(l){Object.assign(l,i,{id:l.id,convo:l.convo});imported.push(l);touched.add(l.id);if(!n)n=l.id;o++}
    else{profiles.push(i);imported.push(i);touched.add(i.id);if(!n)n=i.id;t++}
  }
  if(imported.length){
    const rest=profiles.filter(p=>p&&!touched.has(p.id));
    profiles=imported.concat(rest);
    normalizeDisabledOrder();
  }
  saveProfiles();
  if(n){activeId=n;draft=null;activeTab="setup";saveActive()}
  renderKeyList();renderDetail();
  toast("Added "+t+" · updated "+o)
}

function openImportDiffModal(e){
  const t=document.createElement("div");
  t.className="modal-backdrop";
  const o=e.filter(e=>"add"===e.action).length,
        n=e.filter(e=>"update"===e.action).length,
        s=e.reduce((e,t)=>e+t.modelCount,0);
  t.innerHTML=`
    <div class="modal">
      <div class="modal-hd">
        <div><b>Import</b><div style="font-size:.75rem;color:var(--label-3);margin-top:2px">${e.length} key${1===e.length?"":"s"} · ${s} model${1===s?"":"s"} · <span style="color:var(--green)">${o} new</span> · <span style="color:var(--orange)">${n} update</span></div></div>
        <button class="btn ghost sm" data-cancel>Cancel</button>
      </div>
      <div class="modal-body">
        <div class="imp-list">
          ${e.map((e,t)=>`
            <label class="imp-row">
              <input type="checkbox" data-idx="${t}" checked>
              <div class="imp-badge ${e.action}">${"add"===e.action?"NEW":"UPD"}</div>
              <div class="imp-main">
                <div class="imp-name">${esc(e.name)}</div>
                <div class="imp-url">${esc(e.baseURL)}${isAnthropicURL(e.baseURL)?' <span style="color:var(--blue)">· Anthropic</span>':""}</div>
              </div>
              <div class="imp-meta">${e.modelCount} model${1===e.modelCount?"":"s"}${e.raw&&e.raw.disabled?' · <span style="color:var(--orange)">disabled</span>':""}${e.apiKey?"":' · <span style="color:var(--orange)">no key</span>'}</div>
            </label>`).join("")}
        </div>
      </div>
      <div class="modal-ft">
        <button class="btn ghost" data-cancel>Cancel</button>
        <button class="btn primary" data-apply>Import</button>
      </div>
    </div>`;
  document.body.appendChild(t);
  t.classList.add("modal-in");
  void t.offsetHeight;
  t.classList.remove("modal-in");
  const a=()=>t.remove();
  t.addEventListener("click",e=>{e.target===t&&a()});
  t.querySelectorAll("[data-cancel]").forEach(e=>e.onclick=a);
  t.querySelector("[data-apply]").onclick=()=>{
    t.querySelectorAll("input[type=checkbox]").forEach(t=>{const o=+t.dataset.idx;e[o].skip=!t.checked});
    a();applyImportPlan(e)
  }
}

function wipeAll(){
  confirm("Delete all keys and settings in this browser? Cannot be undone.")
    &&(function(){try{Object.values(LS).forEach(e=>localStorage.removeItem(e))}catch(_){}location.reload()})()
}

function applyTheme(e){
  document.body.classList.toggle("dark","dark"===e);
  const m=$("iconMoon"),s=$("iconSun");
  if(m)m.style.display="dark"===e?"block":"none";
  if(s)s.style.display="light"===e?"block":"none";
}
function toggleTheme(){
  currentTheme="dark"===currentTheme?"light":"dark";
  try{localStorage.setItem(LS.theme,currentTheme)}catch(_){}
  // Colour-only cross-fade: the .theme-anim class arms the transitions, the
  // class comes off right after they finish so nothing keeps transitioning.
  const b=document.body;
  b.classList.add("theme-anim");
  applyTheme(currentTheme);
  clearTimeout(window._themeAnimT);
  window._themeAnimT=setTimeout(()=>b.classList.remove("theme-anim"),260)
}

function toggleMoreMenu(e){
  const t=$("moreMenu"),o=void 0!==e?e:!t.classList.contains("open");
  t.classList.toggle("open",o)
}
function bubbleSourceText(t){
  try{
    const ds=t&&t.dataset;
    if(!ds)return null;
    const streamId=ds.liveStream?(ds.keyId||""):(ds.streamKeyId||"");
    if(streamId){const st=_smGet(streamId);if(st)return String(st.lastText||"")}
    if(ds.mdIdx!==undefined&&ds.mdIdx!==""){
      const p=activeProfile(),m=p&&(p.convo||[])[+ds.mdIdx];
      if(m&&"string"==typeof m.content)return m.content
    }
  }catch(_){}
  return null
}
function copyBubbleText(e){
  let t=e;
  if(e.classList&&e.classList.contains("bubble-copy")){
    const o=e.closest(".bubble-wrap");
    t=o?o.querySelector(".bubble"):e
  }
  const src=bubbleSourceText(t);
  if(src!==null&&src!==""){
    clip(src).then(()=>toast("Copied message content")).catch(()=>toast("Copy failed"));
    return
  }
  // innerText includes the "Copy" label of every code-block button. Detach the
  // buttons, read, reattach — all synchronous, so nothing paints without them.
  // (A detached clone would lose innerText's visual line breaks.)
  let text="";
  try{
    const btns=t&&t.querySelectorAll?Array.from(t.querySelectorAll(".code-copy")):[];
    const marks=btns.map(b=>({b:b,parent:b.parentNode,next:b.nextSibling}));
    marks.forEach(m=>m.b.remove());
    text=(t&&t.innerText)||"";
    marks.forEach(m=>m.parent&&m.parent.insertBefore(m.b,m.next));
  }catch(_){text=(t&&t.innerText)||""}
  clip(text).then(()=>toast("Copied message content")).catch(()=>toast("Copy failed"))
}

const $=e=>document.getElementById(e),
      esc=e=>String(e??"").replace(/[&<>"']/g,e=>({"&":"&amp;","<":"&lt;",">":"&gt;",'"':"&quot;","'":"&#39;"}[e])),
      uid=()=>Date.now().toString(36)+Math.random().toString(36).slice(2,8),
      PROVIDERS=[
        {name:"Anthropic",baseURL:"https://api.anthropic.com/v1",kind:"anthropic"},
        {name:"OpenAI",baseURL:"https://api.openai.com/v1"},
        {name:"OpenRouter",baseURL:"https://openrouter.ai/api/v1"},
        {name:"Groq",baseURL:"https://api.groq.com/openai/v1"},
        {name:"DeepSeek",baseURL:"https://api.deepseek.com/v1"},
        {name:"Cerebras",baseURL:"https://api.cerebras.ai/v1"},
        {name:"Google AI Studio",baseURL:"https://generativelanguage.googleapis.com/v1beta/openai"},
        {name:"Mistral",baseURL:"https://api.mistral.ai/v1"},
        {name:"Together",baseURL:"https://api.together.xyz/v1"},
        {name:"Fireworks",baseURL:"https://api.fireworks.ai/inference/v1"},
        {name:"xAI",baseURL:"https://api.x.ai/v1"},
        {name:"NVIDIA NIM",baseURL:"https://integrate.api.nvidia.com/v1"},
        {name:"GitHub Models",baseURL:"https://models.github.ai/inference"},
        {name:"LM Studio",baseURL:"http://localhost:1234/v1"},
        {name:"Ollama",baseURL:"http://localhost:11434/v1"},
        {name:"Custom",baseURL:""}
      ],
      ANTHROPIC_KNOWN_MODELS=[
        {id:"claude-opus-4-5",name:"Claude Opus 4.5"},
        {id:"claude-opus-4-1",name:"Claude Opus 4.1"},
        {id:"claude-opus-4-0",name:"Claude Opus 4"},
        {id:"claude-sonnet-4-5",name:"Claude Sonnet 4.5"},
        {id:"claude-sonnet-4-0",name:"Claude Sonnet 4"},
        {id:"claude-3-7-sonnet-latest",name:"Claude 3.7 Sonnet"},
        {id:"claude-3-5-haiku-latest",name:"Claude 3.5 Haiku"},
        {id:"claude-3-5-sonnet-latest",name:"Claude 3.5 Sonnet"},
        {id:"claude-3-haiku-20240307",name:"Claude 3 Haiku"}
      ],
      LS={profiles:"janus_profiles",active:"janus_active",theme:"janus_theme"},
      SYS_PROMPT="You are a helpful assistant. Keep responses brief unless asked otherwise.",
      PG_INPUT_MAX_H=180,
      KNOWN_ENDPOINTS=/\/(chat\/completions|completions|models|embeddings|responses|audio\/[a-z]+|images\/[a-z]+|moderations)\/?$/i;

// Storage keys were renamed with the app (akt4_* -> janus_*). Carry saved
// data over exactly once so nothing is lost on upgrade, then drop the old keys.
(function(){try{
  const m={"akt4_profiles":LS.profiles,"akt4_active":LS.active,"akt4_theme":LS.theme};
  for(const k of Object.keys(m)){
    const v=localStorage.getItem(k);
    if(v===null)continue;
    if(localStorage.getItem(m[k])===null)localStorage.setItem(m[k],v);
    localStorage.removeItem(k);
  }
}catch(_){}})();

let profiles=[],activeId=null,draft=null,activeTab="setup",
    keySearch="",modelFilter="",nameIsAuto=!0,
    currentTheme=(function(){let t=null;try{t=localStorage.getItem(LS.theme)}catch(_){}return t==="light"||t==="dark"?t:"light";})();

// Hover popup / tooltip for model-pill
let modelTooltipEl = null;

function initModelTooltip() {
  // Scoped to the detail pane with an early bail (was document-wide).
  const root = $("detailInner") || document;
  root.addEventListener("mouseover", (ev) => {
    if (activeTab !== "setup") return;
    const pill = ev.target.closest && ev.target.closest(".model-pill");
    if (!pill) return;
    const modelId = pill.dataset.id;
    if (!modelId) return;

    if (!modelTooltipEl) {
      modelTooltipEl = document.createElement("div");
      modelTooltipEl.className = "model-tooltip";
      document.body.appendChild(modelTooltipEl);
    }
    modelTooltipEl.textContent = modelId;
    modelTooltipEl.classList.add("show");

    // Position relative to pill
    const updatePosition = () => {
      const rect = pill.getBoundingClientRect();
      const tipHeight = modelTooltipEl.offsetHeight || 26;
      const tipWidth = modelTooltipEl.offsetWidth || 100;
      let top = rect.top - tipHeight - 6;
      let left = rect.left + (rect.width - tipWidth) / 2;

      // Ensure it doesn't go offscreen
      if (top < 5) top = rect.bottom + 6;
      if (left < 5) left = 5;
      if (left + tipWidth > window.innerWidth - 5) {
        left = window.innerWidth - tipWidth - 5;
      }

      modelTooltipEl.style.top = top + "px";
      modelTooltipEl.style.left = left + "px";
    };
    updatePosition();
    setTimeout(updatePosition, 0);
  });

  root.addEventListener("mouseout", (ev) => {
    if (!modelTooltipEl) return;
    const pill = ev.target.closest && ev.target.closest(".model-pill");
    if (pill) modelTooltipEl.classList.remove("show");
  });
}

loadState();
initModelTooltip();
profiles.forEach(p=>syncProfileModels(p));
normalizeDisabledOrder();
applyTheme(currentTheme);
if(!activeId)draft=blankProfile();
renderKeyList();
renderDetail();
/* Narrow screens stack the two panes and the detail pane starts translated
   off to the right. On a fresh load with a key already selected that left the
   sidebar as the only thing on screen with no way back. Show the detail pane
   whenever there is something to show. */
syncOpenKeyFlag();
if(window.matchMedia("(max-width:1100px)").matches&&(activeId||draft))showDetailMobile();
/* Refresh time-ago labels in chat bubbles every 30 seconds. Cheap because
   we only touch the active pane and only when the user is on chat. */
setInterval(function(){
  try{
    // Nothing can be seen in a hidden tab, so do not walk the DOM at all.
    if(!_uiVisible()) return;
    const prof = activeProfile();
    if(!prof || activeTab !== "playground") return;
    const log = $("pgLog"); if(!log) return;
    const bubbles = log.querySelectorAll(".bubble-row");
    for(let i=0;i<bubbles.length;i++){
      const b = bubbles[i];
      const ts = b.dataset && b.dataset.ts ? +b.dataset.ts : 0;
      if(ts){
        const t = b.querySelector(".bubble-time");
        if(t){ const ago = timeAgo(ts); if(t.textContent !== ago) t.textContent = ago; }
      }
    }
  }catch(_){}
}, 30000);

window.addEventListener("resize",positionSegThumb);
$("themeBtn").onclick=toggleTheme;
$("addKeyBtn").onclick=newKey;
$("keySearch").addEventListener("input",e=>{keySearch=e.target.value; const c=$("keySearchClear"); c&&c.classList.toggle("show",!!keySearch); updateKeyCountBadge(); filterKeyList()});
$("testAllBtn").onclick=testAll;
$("moreBtn").onclick=e=>{e.stopPropagation();toggleMoreMenu()};
document.addEventListener("click",e=>{
  const t=$("moreMenu");
  t.classList.contains("open")&&!t.contains(e.target)&&e.target!==$("moreBtn")&&toggleMoreMenu(!1)
});
$("exportBtn").onclick=()=>{toggleMoreMenu(!1);exportProfiles()};
$("exportHermesBtn").onclick=()=>{toggleMoreMenu(!1);exportHermesProfiles()};
$("importBtn").onclick=()=>{toggleMoreMenu(!1);importProfiles()};
$("wipeBtn").onclick=()=>{toggleMoreMenu(!1);wipeAll()};

(function(){var b=document.getElementById("openDetailBtn");
  if(b)b.onclick=function(){showDetailMobile()};})();
$("backBtn").onclick=()=>{
  if(window.matchMedia&&window.matchMedia("(max-width:1100px)").matches){
    if(confirmNavAway())showListMobile()
  }
};

document.addEventListener("keydown",e=>{
  const inField=/^(INPUT|TEXTAREA|SELECT)$/.test((e.target&&e.target.tagName)||"");
  const modal=document.querySelector(".modal-backdrop");
  if(e.ctrlKey&&"n"===String(e.key||"").toLowerCase()&&!modal){e.preventDefault();newKey();return}
  // Long chats: jump to the very start or the newest message.
  if(activeTab==="playground"&&(e.ctrlKey||e.metaKey)&&("Home"===e.key||"End"===e.key)){
    const log=$("pgLog");
    if(log){
      e.preventDefault();
      if("End"===e.key){log.scrollTop=log.scrollHeight}
      else{
        // Jumping to the top is only meaningful once the whole chat is built.
        if(!_pgShowAll&&document.getElementById("pgShowAll")){_pgShowAll=true;switchTab("playground",true)}
        const l2=$("pgLog");if(l2)l2.scrollTop=0;
      }
      return;
    }
  }
  if("Escape"===e.key){
    if(modal){modal.remove();return}
    // While a reply is streaming on this key, Escape stops it.
    const prof=activeProfile();
    if(prof&&_smGet(prof.id)){pgStop();return}
    if($("moreMenu").classList.contains("open")){toggleMoreMenu(!1);return}
    if(inField&&e.target.value){e.target.blur();return}
    if(document.getElementById("app").classList.contains("show-detail"))showListMobile()
  }
});

/* Inline on* handlers resolve against the global scope. This is a classic
   (non-module) script, so every top-level function declaration above is already
   a property of window — no re-exporting needed. */
</script>
</body>
</html>

HTML_END_OF_FILE

# One canonical status table, shared by the buffered and streaming senders.
my %HTTP_STATUS = (
  200 => "OK", 201 => "Created", 202 => "Accepted", 204 => "No Content",
  304 => "Not Modified",
  400 => "Bad Request", 401 => "Unauthorized", 403 => "Forbidden",
  404 => "Not Found", 405 => "Method Not Allowed", 408 => "Request Timeout",
  409 => "Conflict", 413 => "Payload Too Large", 429 => "Too Many Requests",
  431 => "Request Header Fields Too Large",
  500 => "Internal Server Error", 501 => "Not Implemented",
  502 => "Bad Gateway", 503 => "Service Unavailable", 504 => "Gateway Timeout",
);

# Character strings from decode_json / encode_json must become bytes before
# length() or socket write — on Windows, counting characters under-reports
# Content-Length and CRLF layers can corrupt JSON bodies.
sub _to_bytes {
  my ($s) = @_;
  return "" if !defined($s);
  $s = "$s";
  utf8::encode($s) if utf8::is_utf8($s);
  return $s;
}

# Windows Perl applies CRLF translation on socket IO unless forced to raw
# bytes — that injects stray \r into proxied JSON and breaks response.json().
sub _prepare_client_sock {
  my ($client) = @_;
  $client->autoflush(1);
  binmode($client, ':raw');
}

# Reflect Origin only when it matches Host (loopback DNS-rebinding guard).
sub _cors_headers {
  my ($req) = @_;
  my %h;
  my $origin = ($req && $req->{headers}) ? ($req->{headers}->{origin} // "") : "";
  if ($origin ne "") {
    my ($origin_host) = $origin =~ m{^https?://([^/]+)$}i;
    if ($origin_host && _is_local_authority($origin_host)) {
      $h{"Access-Control-Allow-Origin"} = $origin;
      $h{"Vary"} = "Origin";
      $h{"Access-Control-Allow-Credentials"} = "true";
      $h{"Access-Control-Allow-Methods"} = "GET, POST, PUT, PATCH, DELETE, HEAD, OPTIONS";
      $h{"Access-Control-Allow-Headers"} = "Content-Type, Authorization, anthropic-version, x-api-key, anthropic-dangerous-direct-browser-access";
      $h{"Access-Control-Max-Age"} = "600";
    }
  }
  return %h;
}

sub _send_resp {
  my ($client, $status, $ctype, $body, $req) = @_;
  $body = "" if !defined($body);
  my $body_bytes = _to_bytes($body);
  my $status_msg = $HTTP_STATUS{$status} || "OK";
  my %h = (
    "Content-Type" => $ctype,
    "Cache-Control" => "no-store",
    "Connection" => "close",
    "X-Content-Type-Options" => "nosniff",
  );
  # Always emit CORS headers so the browser sees them on every response
  # (successful, 4xx, 5xx, proxied, streamed — all of them).
  my %cors = _cors_headers($req);
  while (my ($k, $v) = each %cors) { $h{$k} = $v; }
  # 204/304 must not carry a body length.
  $h{"Content-Length"} = length($body_bytes) if $status != 204 && $status != 304;
  print {$client} "HTTP/1.1 $status $status_msg\r\n";
  for my $k (sort keys %h) {
    print {$client} "$k: $h{$k}\r\n";
  }
  print {$client} "\r\n";
  print {$client} $body_bytes;
}

sub _send_stream_headers {
  my ($client, $status, $ctype, $req) = @_;
  my $status_msg = $HTTP_STATUS{$status} || "OK";
  my %h = (
    "Content-Type" => $ctype,
    "Cache-Control" => "no-store",
    "Connection" => "close",
    "X-Content-Type-Options" => "nosniff",
  );
  # CORS headers must also be present on streamed proxy responses — the
  # browser reads them as part of the fetch response and will hide the body
  # (TypeError) if Access-Control-Allow-Origin is missing.
  my %cors = _cors_headers($req);
  while (my ($k, $v) = each %cors) { $h{$k} = $v; }
  print {$client} "HTTP/1.1 $status $status_msg\r\n";
  for my $k (sort keys %h) { print {$client} "$k: $h{$k}\r\n"; }
  print {$client} "\r\n";
}

sub _read_request {
  my ($client) = @_;
  my $buf = "";
  my $deadline = time() + 15;
  while ($buf !~ /\r?\n\r?\n/s) {
    if (time() > $deadline) { return { _error => "Timeout reading headers", _status => 408 }; }
    my $sel = IO::Select->new($client);
    my @r = $sel->can_read(0.5);
    next if !@r;
    my $chunk = "";
    my $n = sysread($client, $chunk, 4096);
    # Peer closed before sending a complete request: nothing to reply to.
    return { _closed => 1 } if !defined($n) || $n == 0;
    $buf .= $chunk;
    if (length($buf) > 131072) {
      return { _error => "Request headers too large", _status => 431 };
    }
  }

  my ($head, $rest) = split(/\r?\n\r?\n/s, $buf, 2);
  my @lines = split(/\r?\n/, $head // "");
  my $req_line = shift(@lines) // "";
  my ($method, $raw_path) = (split(/\s+/, $req_line, 3))[0, 1];
  $method ||= "";
  $raw_path ||= "/";

  my %headers;
  for my $ln (@lines) {
    next if $ln !~ /^([^:]+):\s*(.*)$/;
    $headers{ lc($1) } = $2;
  }

  my $cl = $headers{"content-length"} // 0;
  $cl = 0 if $cl !~ /^\d+$/;
  $cl = int($cl);
  if ($cl > 120_000_000) {
    return { _error => "Request body too large", _status => 413 };
  }

  my $body = $rest // "";
  while (length($body) < $cl) {
    if (time() > $deadline) { return { _error => "Timeout reading body", _status => 408 }; }
    my $sel = IO::Select->new($client);
    my @r = $sel->can_read(0.5);
    next if !@r;
    my $chunk = "";
    my $n = sysread($client, $chunk, $cl - length($body));
    last if !defined($n) || $n == 0;
    $body .= $chunk;
  }

  my $path = $raw_path;
  $path =~ s/\?.*$//;
  return {
    method   => uc($method),
    path     => $path,
    raw_path => $raw_path,
    headers  => \%headers,
    body     => $body,
  };
}

# Split "host:port", "[::1]:port" or a bare host into (host, port).
sub _split_authority {
  my ($hp) = @_;
  return ("", "") if !defined($hp) || $hp eq "";
  $hp = lc($hp);
  return ($1, $2) if $hp =~ /^\[([^\]]+)\]:(\d+)$/;
  return ($1, "") if $hp =~ /^\[([^\]]+)\]$/;
  return ($1, $2) if $hp =~ /^([^:]+):(\d+)$/;
  return ($hp, "");
}

# Names this machine's own hosts file points at loopback. A DNS-rebinding
# attacker cannot add entries here, so honouring them keeps the guard intact --
# while a literal string match would reject anyone who reaches the GUI through
# an /etc/hosts alias (janus.local, ...), making every API call fail with 403.
my %LOOPBACK_ALIAS;
my $LOOPBACK_ALIAS_STAMP = 0;
sub _loopback_alias {
  my ($name) = @_;
  return 0 if !defined($name) || $name eq "";
  my @files = ();
  if ($^O eq "MSWin32") {
    my $root = $ENV{SystemRoot} || $ENV{windir} || "C:\\Windows";
    push @files, $root . "\\System32\\drivers\\etc\\hosts";
  } else {
    push @files, "/etc/hosts";
  }
  # Re-read when a hosts file changes, so a live edit takes effect at once.
  my $stamp = join(",", map { my @st = stat($_); @st ? $st[9] : 0 } @files);
  if ($stamp ne $LOOPBACK_ALIAS_STAMP) {
    %LOOPBACK_ALIAS = ();
    for my $file (@files) {
      open(my $fh, "<", $file) or next;
      while (my $line = <$fh>) {
        $line =~ s/\r//g;
        $line =~ s/#.*//;
        my @field = split(" ", $line);
        next if @field < 2;
        my $addr = shift @field;
        next if $addr !~ /^(?:127\.\d{1,3}\.\d{1,3}\.\d{1,3}|::1|0:0:0:0:0:0:0:1|::ffff:127\.\d{1,3}\.\d{1,3}\.\d{1,3})$/i;
        for my $alias (@field) {
          $alias =~ s/\.$//;
          next if $alias eq "";
          $LOOPBACK_ALIAS{lc $alias} = 1;
        }
      }
      close($fh);
    }
    $LOOPBACK_ALIAS_STAMP = $stamp;
  }
  return $LOOPBACK_ALIAS{lc $name} ? 1 : 0;
}

# Reject /proxy requests whose Origin is not this server (rebinding guard).
sub _is_local_authority {
  my ($hp) = @_;
  my ($h, $p) = _split_authority($hp);
  return 0 if $h eq "";
  return 0 if $p ne "" && $LISTEN_PORT && $p != $LISTEN_PORT;
  $h =~ s/\.$//;
  return 1 if $h eq "127.0.0.1" || $h eq "localhost" || $h eq "::1";
  # Any other name is only local if this machine's hosts file says it is.
  return _loopback_alias($h);
}

sub _handle_proxy {
  my ($client, $req) = @_;
  my $origin = $req->{headers}->{origin} // "";
  my $host_header = $req->{headers}->{host} // "";
  if (!_is_local_authority($host_header)) {
    return _send_resp($client, 403, "application/json; charset=utf-8", encode_json({ error => "Proxy access denied: unexpected Host header" }), $req);
  }
  if ($origin ne "") {
    my ($origin_host) = $origin =~ m{^https?://([^/]+)$}i;
    if (!$origin_host || !_is_local_authority($origin_host) || lc($origin_host) ne lc($host_header)) {
      return _send_resp($client, 403, "application/json; charset=utf-8", encode_json({ error => "Cross-origin proxy access denied" }), $req);
    }
  }
  my $body = $req->{body} // "";
  my $payload = eval { decode_json($body) };
  if (!$payload || ref($payload) ne 'HASH' || !$payload->{url}) {
    return _send_resp($client, 400, "application/json; charset=utf-8", encode_json({ error => "Invalid proxy request: missing url" }), $req);
  }

  my $target_url = "$payload->{url}";
  my $target_method = uc($payload->{method} || "GET");
  if ($target_url !~ m{^https?://}i) {
    return _send_resp($client, 400, "application/json; charset=utf-8", encode_json({ error => "Only http:// and https:// proxy URLs are allowed" }), $req);
  }
  if ($target_method !~ /^(GET|POST|PUT|PATCH|DELETE|HEAD)$/) {
    return _send_resp($client, 405, "application/json; charset=utf-8", encode_json({ error => "Unsupported proxy method" }), $req);
  }
  my $target_headers = $payload->{headers} || {};
  my $target_body = $payload->{body};

  my $ua = LWP::UserAgent->new(
    agent => "janus-config-editor/$APP_VER",
    timeout => 45,
    # Follow 3xx for all methods; LWP defaults to GET/HEAD (was 'HTTP 307' bugs).
    max_redirect => 5,
    requests_redirectable => [ "GET", "HEAD", "POST", "PUT", "PATCH", "DELETE" ],
  );

  my $lwp_req = HTTP::Request->new($target_method => _to_bytes($target_url));
  if (ref($target_headers) eq 'HASH') {
    for my $k (keys %$target_headers) {
      next if lc($k) eq 'host' || lc($k) eq 'content-length' || lc($k) eq 'connection' || lc($k) eq 'accept-encoding';
      next if ref($target_headers->{$k});
      my $hv = $target_headers->{$k};
      # {env:VAR} header placeholders resolve from this machine's environment.
      if ($hv =~ /\{env:([A-Za-z_][A-Za-z0-9_]*)\}/i) {
        my $missing = "";
        $hv =~ s/\{env:([A-Za-z_][A-Za-z0-9_]*)\}/
          my $ev = $ENV{$1};
          (defined($ev) && length($ev)) ? $ev : do { $missing = $1 unless length $missing; "" };
        /gei;
        if (length $missing) {
          return _send_resp($client, 400, "application/json; charset=utf-8",
            encode_json({ error => { message =>
              "The environment variable '$missing' is not set on this machine, but this key is stored as {env:$missing}. Set the variable and restart Janus, or paste the literal API key instead." } }), $req);
        }
      }
      $lwp_req->header($k => _to_bytes($hv));
    }
  }

  if (defined($target_body) && length($target_body) > 0) {
    my $body_bytes = _to_bytes($target_body);
    $lwp_req->content($body_bytes);
    $lwp_req->header("Content-Length" => length($body_bytes));
  }

  my $headers_sent = 0;
  my $lwp_res;
  my $ok = eval {
    $lwp_res = $ua->request($lwp_req, sub {
      my ($chunk, $res) = @_;
      if (!$headers_sent) {
        my $status = $res->code || 500;
        my $ctype = $res->header("Content-Type") || "application/octet-stream";
        _send_stream_headers($client, $status, $ctype, $req);
        $headers_sent = 1;
      }
      print {$client} _to_bytes($chunk) or die "client disconnected";
    });
    1;
  };
  if (!$ok) {
    return if $headers_sent;
    return _send_resp($client, 502, "application/json; charset=utf-8", encode_json({ error => "Proxy request failed" }), $req);
  }
  if (!$headers_sent) {
    # Empty stream: pass real body through, synthesise an error if none.
    my $status = $lwp_res ? ($lwp_res->code || 500) : 500;
    my $ctype = $lwp_res ? ($lwp_res->header("Content-Type") || "application/json; charset=utf-8") : "application/json; charset=utf-8";
    my $body = "";
    if ($lwp_res) {
      $body = $lwp_res->content;
      $body = "" if !defined($body);
    }
    if ($body eq "" && $status >= 400) {
      my $why = $lwp_res ? ($lwp_res->message || "") : "Proxy request failed";
      $why = "Proxy request failed" if $why eq "";
      if ($status == 501 && $target_url =~ m{^https://}i) {
        $why .= " (https:// requests need the LWP::Protocol::https module)";
      }
      $ctype = "application/json; charset=utf-8";
      $body = encode_json({ error => $why });
    }
    _send_resp($client, $status, $ctype, $body, $req);
  }
}

sub _handle_request {
  my ($client, $req) = @_;
  my $path = $req->{path};
  my $method = $req->{method};

  # Answer preflight with CORS headers or the browser blocks the real request.
  if ($method eq "OPTIONS") {
    return _send_resp($client, 204, "text/plain", "", $req);
  }
  if ($path eq "/" || $path eq "/index.html" || $path eq "/app") {
    return _send_resp($client, 200, "text/html; charset=utf-8", $HTML, $req);
  }
  if ($path eq "/ping") {
    return _send_resp($client, 200, "application/json; charset=utf-8", encode_json({ ok => 1, status => "running", time => time() }), $req);
  }
  if ($method eq "POST" && $path eq "/hb") {
    my $body = $req->{body} // "";
    my $payload = eval { decode_json($body) };
    my $sid = ($payload && ref($payload) eq "HASH") ? ($payload->{sid} // "") : "";
    $sid = "$sid";
    $sid =~ s/[^A-Za-z0-9]//g;
    if ($sid ne "") {
      $sessions{$sid} = time();
      $ui_seen = 1;
      _cancel_shutdown();
    }
    return _send_resp($client, 200, "application/json; charset=utf-8", encode_json({ ok => JSON::PP::true }), $req);
  }
  if ($method eq "POST" && $path eq "/bye") {
    my $now = time();
    my $body = $req->{body} // "";
    my $payload = eval { decode_json($body) };
    my $sid = ($payload && ref($payload) eq "HASH") ? ($payload->{sid} // "") : "";
    $sid = "$sid";
    $sid =~ s/[^A-Za-z0-9]//g;
    delete $sessions{$sid} if $sid ne "";
    _prune_sessions($now);
    if ($ui_seen && !keys(%sessions)) {
      _maybe_schedule_shutdown($now, "UI closed");
    }
    return _send_resp($client, 200, "application/json; charset=utf-8", encode_json({ ok => JSON::PP::true }), $req);
  }
  if ($path eq "/proxy") {
    return _handle_proxy($client, $req);
  }

  my $safe_path = $path;
  $safe_path =~ s/[^\x20-\x7E]//g;
  return _send_resp($client, 404, "text/plain; charset=utf-8", "Not Found: $safe_path", $req);
}

my $host = $DEFAULT_HOST;
my $requested_port = $ARGV[0] || $ENV{PORT} || 0;
# Validate port arg.
my $port = ($requested_port =~ /^\d+$/ && $requested_port > 0 && $requested_port < 65536)
  ? int($requested_port) : 0;
if ($requested_port && !$port) {
  _log_ln("Ignoring invalid port '$requested_port'; picking one automatically.");
}
my @try_ports;
if ($port) {
  @try_ports = ($port .. ($port + 20));
} else {
  @try_ports = (4444..4464, 8080..8100, 8765..8785, 8888..8908, 9000..9020);
}
my $server;
for my $p (@try_ports) {
  $server = IO::Socket::INET->new(
    LocalAddr => $host,
    LocalPort => $p,
    Proto     => "tcp",
    Listen    => 32,
    ReuseAddr => 1,
    # On Windows, ReuseAddr alone is enough for TIME_WAIT rebind; don't set
    # ReusePort because it isn't supported by the bundled IO::Socket::INET on
    # older Strawberry builds and throws a warning.
    (($^O ne 'MSWin32') ? (ReusePort => 0) : ()),
  );
  if ($server) { $port = $p; last; }
}
die "Failed to bind to any port on $host\n" if !$server;

$server->autoflush(1);
# Explicit FD_CLOEXEC: exec'd launchers must not hold the listener.
eval { require Fcntl; fcntl($server, Fcntl::F_SETFD(), Fcntl::FD_CLOEXEC()); 1; };
# Raw binmode listener (Win :crlf safety).
eval { binmode($server, ':raw'); 1; };
$LISTEN_PORT = $port;
my $url = "http://$host:$port/";

# Stash listener for _cleanup_and_exit().
$_server_socket = $server;

# Single-instance lock; stale locks (dead PID) are taken over.
my $lock_path = ($ENV{TMPDIR} || $ENV{TEMP} || $ENV{TMP} || "/tmp") . "/janus-config-editor.lock";
# Byte-string path for unlink safety.
$lock_path = _to_bytes($lock_path);
$_lock_path_cleanup = $lock_path;
my $lock_fh;
if (open($lock_fh, ">>", $lock_path)) {
  # The lock fh must never survive an exec()'d browser launcher either.
  eval { require Fcntl; fcntl($lock_fh, Fcntl::F_SETFD(), Fcntl::FD_CLOEXEC()); 1; };
  $_lock_fh_cleanup = $lock_fh;
  # flock when available; else PID-check fallback.
  my $flock_available = 0;
  my $flock_busy = 0;
  my $lock_pid = 0;
  eval {
    require Fcntl;
    $flock_available = 1;
    if (flock($lock_fh, Fcntl::LOCK_EX() | Fcntl::LOCK_NB())) {
      # We got the lock. Read whatever previous contents existed before
      # truncating — if the PID inside is no longer alive (crashed run),
      # that's fine; we own the lock now.
      seek($lock_fh, 0, 0);
      my $old = do { local $/; <$lock_fh> } // "";
      ($lock_pid) = $old =~ /^pid=(\d+)/m;
      seek($lock_fh, 0, 0);
      truncate($lock_fh, 0);
      print {$lock_fh} "pid=$$\nurl=$url\nport=$port\n";
      select((select($lock_fh), $| = 1)[0]);
    } else {
      $flock_busy = 1;
    }
    1;
  };
  # No flock: PID check against the lock file contents.
  if (!$flock_available || $@) {
    seek($lock_fh, 0, 0);
    my $old = do { local $/; <$lock_fh> } // "";
    my ($old_pid) = $old =~ /^pid=(\d+)/m;
    if ($old_pid && kill(0, $old_pid)) {
      $flock_busy = 1;
      # Best-effort read URL
      my ($existing_url) = $old =~ /^url=(\S+)/m;
      _log_ln("Another $APP_NAME instance is already running.");
      _log_ln($existing_url ? "Open this URL: $existing_url" : "Close the other instance, or open the URL it printed.");
      # wperl has no console: surface a browser tab even on conflict.
      _open_browser_async($existing_url) if $existing_url;
      $_lock_fh_cleanup = undef;
      $_lock_path_cleanup = undef;
      _cleanup_and_exit(0);
    }
    # Stale lock: truncate and claim it.
    seek($lock_fh, 0, 0);
    truncate($lock_fh, 0);
    print {$lock_fh} "pid=$$\nurl=$url\nport=$port\n";
    select((select($lock_fh), $| = 1)[0]);
    $flock_busy = 0;
  }
  if ($flock_available && $flock_busy) {
    my $existing = "";
    eval {
      open(my $rfh, "<", $lock_path) or die $!;
      local $/;
      $existing = <$rfh> // "";
      close($rfh);
      1;
    };
    my ($existing_url) = $existing =~ /url=(\S+)/;
    my ($existing_pid) = $existing =~ /^pid=(\d+)/m;
    # If the lock holder's PID is no longer alive (crashed without cleanup),
    # the lock is stale — take it over instead of bailing.
    if ($existing_pid && !kill(0, $existing_pid)) {
      _log_ln("Found stale lock (pid $existing_pid not running); taking over.");
      flock($lock_fh, Fcntl::LOCK_EX() | Fcntl::LOCK_NB());
      seek($lock_fh, 0, 0);
      truncate($lock_fh, 0);
      print {$lock_fh} "pid=$$\nurl=$url\nport=$port\n";
    } else {
      _log_ln("Another $APP_NAME instance is already running.");
      _log_ln($existing_url ? "Open this URL: $existing_url" : "Close the other instance, or open the URL it printed.");
      # See the note above: without a console, always surface a browser tab.
      _open_browser_async($existing_url) if $existing_url;
      # Skip the lock cleanup — the running instance owns it.
      $_lock_fh_cleanup = undef;
      $_lock_path_cleanup = undef;
      _cleanup_and_exit(0);
    }
  }
}

_log_ln("$APP_NAME v$APP_VER listening on $host:$port");
_log_ln("Open this exact URL in your browser: $url");
_log_ln("Closing the browser tab/window will auto-stop the server.");
_log_ln("Press Ctrl+C to stop manually.");

sub _find_executable {
  my ($name) = @_;
  return if !defined($name) || $name eq "";
  if ($name =~ m{[/\\]}) {
    return $name if -f $name && (-x $name || $^O eq "MSWin32");
    return;
  }
  my $sep = $^O eq "MSWin32" ? ";" : ":";
  my @ext = $^O eq "MSWin32" ? ("", ".exe", ".cmd", ".bat") : ("");
  for my $dir (split(/\Q$sep\E/, $ENV{PATH} || "")) {
    next if $dir eq "";
    for my $ext (@ext) {
      my $path = $dir . "/" . $name . $ext;
      return $path if -f $path && (-x $path || $^O eq "MSWin32");
    }
  }
  return;
}

sub _win_browser_candidates {
  my $pf   = $ENV{ProgramFiles}        || "C:\\Program Files";
  my $pf86 = $ENV{"ProgramFiles(x86)"} || "C:\\Program Files (x86)";
  my $lad  = $ENV{LOCALAPPDATA}        || "";
  my @c;
  push @c, $lad . "\\Microsoft\\Edge\\Application\\msedge.exe" if $lad;
  push @c,
    $pf86 . "\\Microsoft\\Edge\\Application\\msedge.exe",
    $pf   . "\\Microsoft\\Edge\\Application\\msedge.exe",
    $pf   . "\\Google\\Chrome\\Application\\chrome.exe",
    $pf86 . "\\Google\\Chrome\\Application\\chrome.exe";
  push @c, $lad . "\\Google\\Chrome\\Application\\chrome.exe" if $lad;
  push @c,
    $pf   . "\\Mozilla Firefox\\firefox.exe",
    $pf86 . "\\Mozilla Firefox\\firefox.exe";
  return @c;
}

sub _open_browser_async {
  my ($url) = @_;
  # Strawberry Perl's fork() is unreliable on MSWin32; spawn the browser directly.
  if ($^O eq "MSWin32") {
    # cmd.exe /c start flashes a console window (and can leave a stray shell
    # in the background). rundll32 opens the default browser with no console;
    # system(1, ...) is P_NOWAIT on Win32, so we never block either.
    my $sysroot = $ENV{SystemRoot} || $ENV{windir} || "C:\\Windows";
    my $rundll  = $sysroot . "\\System32\\rundll32.exe";
    if (-f $rundll) {
      my $rc = eval { system(1, $rundll, "url.dll,FileProtocolHandler", $url) };
      return if defined($rc) && $rc > 0;
    }
    # Fall back to launching a known browser directly - still no shell.
    for my $exe (_win_browser_candidates()) {
      next if !-f $exe;
      my $rc = eval { system(1, $exe, $url) };
      return if defined($rc) && $rc > 0;
    }
    # Last resort. Keep the window hidden by going through start /b.
    my @cmd = ($ENV{COMSPEC} || "cmd", "/c", "start", "/b", "", $url);
    eval { system(1, @cmd) };
    return;
  }
  my $pid = fork();
  return if !defined($pid) || $pid != 0;

  # Child: drop inherited listener+lock so a slow launch can't hold the port.
  eval { close($_server_socket) if $_server_socket; 1; };
  eval { close($server) if $server; 1; };
  # The single-instance lock filehandle is inherited too: while this child
  # (or a slow browser launch it waits on) lives, the flock would survive the
  # server's own exit and falsely report "another instance is running".
  eval { close($_lock_fh_cleanup) if $_lock_fh_cleanup; 1; };

  # The parent ignores CHLD to reap proxy workers. The browser-opening child
  # must restore the default while system() waits for the one chosen launcher.
  $SIG{CHLD} = "DEFAULT";
  eval { POSIX::setsid(); 1; };
  eval { open(STDIN, "<", "/dev/null"); 1; };
  eval { open(STDOUT, ">", "/dev/null"); 1; };
  eval { open(STDERR, ">", "/dev/null"); 1; };

  # NOTE: MSWin32 already returned above, so this list is POSIX-only.
  my @openers;
  if ($^O eq "darwin") {
    @openers = ([ "open", $url ]);
  } else {
    @openers = (
      [ "xdg-open", $url ],
      [ "gio", "open", $url ],
      [ "sensible-browser", $url ],
      [ "gnome-open", $url ],
      [ "kde-open", $url ],
      [ "google-chrome", $url ],
      [ "chromium", $url ],
      [ "firefox", $url ],
      [ "brave-browser", $url ],
      [ "microsoft-edge", $url ],
    );
  }

  # Prefer the first available opener. If it fails to spawn (not if the browser
  # process itself exits later), try the next available launcher once.
  for my $cmd (@openers) {
    my $exe = _find_executable($cmd->[0]);
    next if !$exe;
    my @args = @$cmd;
    $args[0] = $exe;
    my $rc = system(@args);
    # system() returns -1 when the program could not be started.
    next if $rc == -1;
    last;
  }
  exit 0;
}

_open_browser_async($url);

my $sel = IO::Select->new($server);
while (1) {
  my $now = time();
  _prune_sessions($now);
  my $count = scalar(keys(%sessions));
  if ($ui_seen && $prev_session_count > 0 && $count == 0) {
    _maybe_schedule_shutdown($now, "UI disconnected");
  }
  # No-UI watchdog: see $NO_UI_QUIT_SEC above.
  if (!$ui_seen && ($now - $started_at) >= $NO_UI_QUIT_SEC) {
    _log_ln("No UI heartbeat within $NO_UI_QUIT_SEC seconds; shutting down.");
    last;
  }
  $prev_session_count = $count;

  if ($shutdown_at && $now >= $shutdown_at) { last; }

  my @ready = $sel->can_read(0.5);
  next if !@ready;
  my $client = $server->accept();
  next if !$client;
  _prepare_client_sock($client);
  my $req = _read_request($client);
  if ($req && $req->{_closed}) {
    # Peer hung up mid-request; writing a response would go nowhere.
    close($client);
    next;
  }
  if ($req) {
    if ($req->{_error}) {
      _send_resp($client, int($req->{_status} || 400), "application/json; charset=utf-8", encode_json({ ok => JSON::PP::false, error => $req->{_error} }), $req);
    } else {
      if ($req->{path} eq "/proxy") {
        # Answer /proxy OPTIONS before reading the body (browser sends no body).
        if ($req->{method} eq "OPTIONS") {
          _send_resp($client, 204, "text/plain", "", $req);
          close($client);
          next;
        }
        # fork per proxy call on Unix; inline on Win32 (thread-fork corrupts IO).
        if ($^O eq "MSWin32") {
          eval { _handle_proxy($client, $req); };
          _log_ln("ERROR handling proxy request: $@") if $@;
          close($client);
          next;
        }
        if (scalar(keys %proxy_worker_pids) >= $MAX_PROXY_WORKERS) {
          # Prune phantom PIDs before the 429 cap check.
          for my $wpid (keys %proxy_worker_pids) {
            delete $proxy_worker_pids{$wpid} if !kill(0, $wpid);
          }
        }
        if (scalar(keys %proxy_worker_pids) >= $MAX_PROXY_WORKERS) {
          _send_resp($client, 429, "application/json; charset=utf-8", encode_json({ error => "Too many concurrent proxy requests" }), $req);
          close($client);
          next;
        }
        my $pid = fork();
        if (!defined($pid)) {
          eval { _handle_proxy($client, $req); };
          _log_ln("ERROR handling proxy request: $@") if $@;
          close($client);
          next;
        }
        if ($pid == 0) {
          # Child: reset signals, drop listener, proxy once, exit.
          $SIG{INT} = 'DEFAULT';
          $SIG{TERM} = 'DEFAULT';
          close($server);
          eval { _handle_proxy($client, $req); };
          _log_ln("ERROR handling proxy request: $@") if $@;
          close($client);
          exit 0;
        }
        $proxy_worker_pids{$pid} = 1;
        close($client);
        next;
      }
      eval { _handle_request($client, $req); };
      if ($@) {
        _log_ln("ERROR handling request: $@");
        _send_resp($client, 500, "application/json; charset=utf-8", encode_json({ ok => JSON::PP::false, error => "Internal Server Error" }), $req);
      }
    }
  } else {
    _send_resp($client, 400, "text/plain; charset=utf-8", "Bad Request");
  }
  close($client);
}

_cleanup_and_exit(0);
