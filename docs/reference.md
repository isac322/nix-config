# 레퍼런스

무엇이 어디에 있고 무엇이 설치되는가. 왜 그런지는 [결정 기록](decisions/)에 있다.

## 구조

```
flake.nix          기기 목록. 각 기기가 어떤 모듈을 조합할지만 정한다
lib/               플랫폼별 옵션 경로가 달라서 모듈이 아닌 순수 데이터로 둔 것
  caches.nix         substituter 와 공개키
  ssh-audit.nix      sshd 알고리즘 프로파일. 맥은 파일로, NixOS 는 settings 로
modules/           시스템 레벨
  common.nix         모든 OS 공통
  darwin.nix         모든 macOS
  nixos.nix          모든 NixOS
  orca.nix           `local.*` 옵션 선언. 광고 주소는 터널에서 읽는다
  t3code.nix         `local.t3code.*` 옵션 선언. 서버 맥의 headless `t3 serve` 설정
  camofox.nix        Darwin Camofox LaunchAgent와 서버 맥의 DeskPad 가상 디스플레이
  camofox-linux.nix  NixOS headless Camofox systemd 서비스
  wireguard.nix      서버 맥의 터널. 앱이 아니라 wg-quick 을 도는 루트 데몬
  auto-login.nix     kcpassword 생성 + FileVault 끄기. Aqua 서비스 때문에 있다
  mas-apps.nix       App Store 전용 앱을 사용자 GUI 세션에서 설치·갱신한다
  roles/
    darwin-laptop.nix   랩탑 macOS
    darwin-server.nix   서버 macOS
hosts/             기기 고유
  bhyoo-macbook-air/
  bhyoo-macbook-pro/
  server/            + hardware-configuration.nix
home/              사용자 레벨 (home-manager)
  common.nix         모든 기기 공통 — 설정의 대부분이 여기 있다
  darwin.nix         모든 macOS
  linux.nix          NixOS 전용
  camofox.nix        두 macOS 역할의 공통 Camofox LaunchAgent
  roles/
    darwin-laptop.nix   데스크톱 앱
    darwin-server.nix   Rust · 언어 서버
pkgs/              nixpkgs 에 없거나 쓸 수 없는 형태인 패키지 + overlay.nix
  pinentry-keychain/  키체인을 읽는 pinentry. 콘솔 없는 맥용
  keychain-totp/     login 키체인의 otpauth URI로 TOTP 코드를 만드는 `totp`. MBP 전용
  camoufox/          고정한 macOS/Linux arm64 브라우저 코어
  camofox-browser/   @askjo/camofox-browser API 서버와 플랫폼별 실행 wrapper
  camofox-url-handler/ macOS HTTP/HTTPS 링크를 Camofox API로 전달하는 app
.claude/skills/    이 레포에 대해 되풀이하는 절차
  ssh-audit/         sshd 권장값이 움직였는지 다시 대조한다
```

축이 셋(OS × 역할 × 기기)인데 상속이 아니라 **조합**으로 푼다
([0002](decisions/0002-compose-not-inherit.md)). 모든 설정은
`common + platform + role + host` 이고, 조합 지점은 `flake.nix` 한 곳뿐이다.

```nix
"bhyoo-macbook-air" = mkDarwin { hostname = "bhyoo-macbook-air"; role = "laptop"; };
"bhyoo-macbook-pro" = mkDarwin { hostname = "bhyoo-macbook-pro"; role = "server"; };
```

## 무엇이 어느 층에 속하나

**모든 macOS** (`modules/darwin.nix`와 그것이 import하는 파일들) — 맥이라면
무조건 같아야 하는 것. 키 리매핑과 단축키 전부(`keyboard.nix`), Finder 전부
(`finder.nix`), Liquid Glass·Spotlight(`appearance.nix`), WARP(`warp.nix`),
Dock, 트랙패드, 키 반복, 데스크탑 비우기, Determinate·캐시, Homebrew 기반과
그 위의 Orca, 그리고 [sshd 가 쓸 알고리즘과 호스트
키](decisions/0027-ssh-audit-profile-shared-by-every-host.md).

마지막 것이 역할이 아닌 이유는 아래 표의 sshd 줄과 갈리는 지점이기도 하다.
누가 들어올 수 있는지는 역할이 정하고, 들어올 때 무엇으로 말하는지는 맥이면 답이
같다. 랩탑에서 원격 로그인을 손으로 켰을 때 그 기계만 약한 편이 훨씬 나쁘다.

**역할 전용** — 역할 파일은 의도적으로 얇다. 맥은 어느 역할이든 같은 맥이라
겉모습 설정은 위층에 있고, 여기에는 진짜로 갈리는 것만 둔다.

| | 랩탑 | 서버 |
|---|---|---|
| 랩탑 전용 데스크톱 앱 (Firefox + cask + MAS) | ✅ | ✖ |
| `nixpkgs-firefox-darwin` 오버레이 | ✅ | ✖ |
| Touch ID 로 sudo (`pam_tid`) | ✅ | ✖ |
| [sshd — 키 전용, root 금지](decisions/0026-sshd-on-the-server-mac.md) | ✖ | ✅ |
| [전원 연결 중엔 뚜껑을 닫아도 안 잠](decisions/0006-clamshell-only-while-on-power.md) · 전원별 유휴 타이머 | ✖ | ✅ |
| Rust · 언어 서버 | ✖ | ✅ |
| [Orca 런타임을 계속 띄우는 LaunchAgent](decisions/0028-orca-runtime-on-the-server-mac.md) · 자동 로그인 | ✖ | ✅ |
| T3 Code (앱 vs `t3 serve` 상주 서버) | Homebrew `t3-code` cask | `t3code-cli` + `t3code-serve` LaunchAgent |
| [GPG pinentry](decisions/0030-gpg-passphrase-without-a-console.md) | pinentry-mac | 키체인 + tty |
| [WireGuard — 앱(랩탑) 대 루트 데몬(서버)](decisions/0029-wireguard-as-a-daemon-on-the-server-mac.md) | 앱 | 데몬 |
| Camofox API · MCP bridge | ✅ (실제 화면) | ✅ (DeskPad 화면) |
| [DeskPad 1920×1080 Aqua 가상 디스플레이](decisions/0031-deskpad-virtual-display-on-clamshell-macos.md) | ✖ | ✅ |
| RustDesk Homebrew client / Direct IP host | client | client + host |
| Spotlight 파일 색인 (`mdutil`) | ✅ | ✖ (`-i off`, `-E`) |
| 데스크톱 위젯 데몬 (`chronod`) | ✅ | ✖ (disable) |
| 사진·미디어 ML 분석 (`photoanalysisd`, `mediaanalysisd`) | ✅ | ✖ (disable) |
| Siri 및 CoreDuet 학습 (`siriknowledged`, `suggestd` 등) | ✅ | ✖ (disable) |
| 진단 보고 및 스핀덤프 (`spindump`, `AutoSubmit`) | ✅ | ✖ (disable) |
| 절전 이미지 (`/var/vm/sleepimage`) | 하이버네이션 (3) | ✖ (hibernatemode 0, 2GB 회수) |
| AirPlay 화면 수신기 | ✅ | ✖ (DisableAirPlayReceiver) |
| AirDrop 및 블루투스 | ✅ | ✅ (파일 전송용 유지) |
| Dock 및 원격 제어 | 기본 | static-only (실행 중 앱 전환 전용) |

두 맥 다 MacBook Pro 급 하드웨어이고 Touch ID 센서도 둘 다 달려 있다. 랩탑에만
있는 이유는 하드웨어가 아니라 역할이다 — 서버 맥은 뚜껑을 닫은 채 SSH 및 WireGuard로만
들어가므로 `pam_tid` 가 프롬프트를 띄울 화면이 없다. 반면 원격 GUI 조작(RustDesk)을 통한
앱 실행·확인과 Dock을 통한 앱 간 전환, 그리고 가끔 사용하는 AirDrop 파일 수발신은
정상 동작해야 하므로 WindowServer, Dock(`static-only`로 실행 중 앱 전환만 가볍게 지원),
AirDrop(`sharingd` + 블루투스)은 유지한다. 그 외에 위젯, 사진 머신러닝 분석, Siri·CoreDuet,
AirPlay 수신기, 스핀덤프, sleepimage 등 불필요한 소비자용 데스크톱 데몬과 디스크 낭비는
원천 차단하여 메모리와 SSD 수명을 보호한다.
**기기 전용** (`hosts/<name>/`) — 정말 그 기계에만 해당하는 것. 지금은
`hostPlatform`과 서버의 `hardware-configuration.nix`뿐이다.

세 층 어디에도 안 맞는 것은 `extraModules` / `extraHomeModules`로 넘긴다 —
한 기계가 미디어 서버를 겸하는 식의 경우.

## OMP 웹 검색 (모든 호스트)

`home/files/omp-agent-config.yml`에서 내장 `web_search`를 켠다. 검색 전용
플러그인은 설치하지 않으며, URL 본문을 읽는 플러그인과 Camofox는 유지한다.
웹 검색 모델과 fallback은 별도로 지정하지 않고 OMP 기본값을 따른다.

일반 검색은 `web/parallel`을 먼저 시도하고, 실패하면 `web/hosted`로 넘어간다.
Parallel 키가 없으면 공개 MCP를 쓰며, 익명 사용량 제한은 서비스 정책을 따른다.
키가 있으면 인증된 API를 쓰므로 무료 사용을 보장하지 않는다. `web/hosted`는
현재 세션 provider의 검색 가능 모델을 별도 요청으로 호출한다. 세션의 대화
이력은 전달하지 않으며, hosted 검색도 실패하면 이후 기본 후보를 시도한다.

각 호스트에서 switch한 뒤 `omp config get web_search.enabled --json`과
`omp plugin list --json`으로 활성화 상태를 확인한다. 새 세션에서 내장 도구로
검색을 요청해 결과와 출처가 돌아오는지 확인한다. `omp search`는 provider를
직접 시험하는 명령이므로 세션 도구 활성화 확인을 대신하지 않는다.

## OMP MCP registry (모든 호스트)

`home/common.nix`가 `~/.omp/agent/mcp.json` 전체를 Home Manager symlink로 만든다.
기본 registry에는 Linear의 공식 remote MCP server가 들어간다.
`local.camofox.enable`이 켜진 모든 호스트에는 session-aware `camofox` stdio
bridge도 같은 registry에 추가된다.

| 이름 | transport | endpoint / command | 인증 |
|---|---|---|---|
| `linear` | streamable HTTP | `https://mcp.linear.app/mcp` | OAuth 2.1 |
| `camofox` | stdio | `camofox-browser-mcp-session omp` | loopback API |

CodeGraph(`@isac322/pi-codegraph`)는 OMP에서는 `~/.omp/plugins`로 로드하고, Claude Code(`~/.claude.json`)와 Codex(`~/.codex/config.toml`)에는 같은 패키지의 `dist/bin/codegraph-mcp.js`를 `codegraph` stdio MCP 서버로 등록한다. 세 클라이언트는 `~/.config/pi-codegraph/config.json`과 `~/.cache/pi-codegraph/daemon` 아래의 단일 CodeGraph 데몬·중앙 인덱스 저장소를 공유한다.

Linear 항목에는 token을 넣지 않는다. OMP가 endpoint의 OAuth metadata를 발견하고,
승인 뒤 credential을 endpoint URL 기준의 auth storage에 별도로 저장한다. 따라서
Home Manager switch는 MCP server 정의만 갱신하고 로그인 상태를 지우거나 Nix
store에 비밀을 복사하지 않는다. 최초 인증과 검증 절차는
[운영](operations.md#linear-mcp-모든-호스트)에 있다.

## Camofox 브라우저 (모든 호스트)

`local.camofox.enable`은 모든 호스트에 loopback Camofox API와 session-aware MCP
bridge를 띄운다. macOS에서는 로그인한 사용자의 Aqua 세션에서 LaunchAgent로
실행한다. MBA는 `local.camofox.virtualDisplay`의 기본값 `false`를 써서 실제
데스크톱을 사용한다. MBP는 이 옵션을 `true`로 켜고 DeskPad 전용 화면을 사용한다.
`virtualDisplay = true`는 `local.autoLogin.enable = true`를 요구한다
([0031](decisions/0031-deskpad-virtual-display-on-clamshell-macos.md)).

서버 맥의 단일 Camofox LaunchAgent는 기존 display layout을 기억하고
`caffeinate -d`를 시작한 뒤, 자동 로그인한 `bhyoo`의 Aqua 세션에서 DeskPad를
실행해 숨긴다. displayplacer가 DeskPad 화면을 1920×1080 main display로 정한
다음 Camofox daemon을 시작한다. LaunchAgent는 세 프로세스를 감시하고, DeskPad가
교체되면 persistent display ID로 새 화면을 다시 채택한다. 종료할 때는 이전
layout을 복원한다. 따라서 닫힌 뚜껑으로 부팅하거나 유휴 상태가 길어져도
Camofox가 사용할 Aqua 화면이 유지된다. 이 스택은 화면만 제공하고, 전체
데스크톱의 원격 화면과 입력은 RustDesk Direct IP가 맡는다.

NixOS server에서는 `modules/camofox-linux.nix`가 `bhyoo` 사용자로 headless systemd
서비스를 실행한다. API는 `127.0.0.1:9377`에만 열리고, 쿠키·프로필·trace와 HOME은
`/var/lib/camofox` 아래에 둔다. 별도 Chrome/Chromium이나 그래픽 원격 접속
스택은 설치하지 않으며, Nix로 패키징한 Camoufox가 `CAMOFOX_HEADLESS=true`로
직접 실행된다.

Home Manager는 OMP, Claude Code, Codex의 `camofox` MCP 등록을 모두 선언적으로
관리한다. OMP는 registry 파일 전체를 받고, Claude Code는 기존 사용자 상태를
보존한 채 관리되는 MCP server set을 받는다. Codex activation은 고정된 Codex CLI로
명령·인자·환경이 정확히 같은지 확인하고, 다를 때만 `camofox` 항목을 교체한다.
따라서 `~/.codex/config.toml`의 다른 MCP 항목, 다른 table, 주석은 그대로 남는다.
`local.camofox.enable = false`이면 세 registry에서 `camofox` 등록이 제거된다.

`userId`는 macOS 계정이 아니라 Camofox의 로그인 상태 identity다. 이 구성은
`CAMOFOX_USER_ID=omp`를 OMP, Claude Code, Codex가 함께 써서 쿠키와 웹 스토리지를
공유한다. 그 안의 `sessionKey`는 `camofox-browser-mcp-session` wrapper가 클라이언트
세션별로 정하며, 탭 목록과 조작 권한을 서로 다른 namespace로 가른다. OMP는 transcript
UUID, Claude Code는 `CLAUDE_CODE_SESSION_ID`를 쓰고, 세션 ID를 MCP 자식에게 주지
않는 클라이언트는 adapter 프로세스별 임시 UUID로 격리한다.
상류 1.13.1의 `sessionKey`는 생성 group만 정하고 list와 기존 탭 조작은 제한하지
않는다. 이 패키지는 MCP의 모든 탭 요청에 key를 전달하고 서버의 lookup과 list를
그 group으로 제한한다. wrapper의 UUID만으로 격리된 척하지 않는다.

`Camofox.app`은 브라우저 코어가 아니라 LaunchServices bridge다. HTTP/HTTPS 기본
handler로 선택하면 URL을 `CAMOFOX_USER_ID=omp`, `sessionKey=default-browser`로 기존
API에 POST한다. 앱 등록과 기본 handler 지정은 switch가 한다. Camofox가 있는 Mac은
자동화 전용이라 이 선택을 시스템 설정에 맡기지 않는다. 원본 `Camoufox.app`이
기본 브라우저가 되면 daemon 밖의 별도 Firefox process와 profile이 생기므로 그 경로는
쓰지 않는다.

각 `userId`의 BrowserContext는 쿠키와 웹 스토리지를 나누지만 같은 Aqua 화면을
사용할 수 있다. RustDesk는 그 화면의 desktop·Dock·menu bar와 위에 놓인 모든 앱을
함께 보여 주며 키보드·포인터·클립보드도 공유한다. 따라서 Camofox의 `userId`나
`sessionKey`는 원격 화면의 격리 경계가 아니다.

Camofox browser는 활성 세션이 없으면 상류 기본값인 약 5분 뒤 종료된다. Node API
daemon은 계속 실행되며 다음 브라우저 요청이 공유 Camoufox 프로세스를 다시 띄운다.
MBP에서는 같은 LaunchAgent가 DeskPad 가상 디스플레이도 계속 유지한다.

| 용도 | 주소 | 주체 |
|---|---|---|
| Camofox API listener | `127.0.0.1:9377` | `@askjo/camofox-browser` |
| OMP/Claude/Codex control bridge | session-aware stdio → `127.0.0.1:9377` | `camofox-browser-mcp-session` → `camofox-browser-mcp` |
| macOS HTTP/HTTPS bridge | LaunchServices → `127.0.0.1:9377/tabs` | `camofox-url-handler` |

각 MCP adapter는 기존 Camofox daemon으로 전달할 뿐 두 번째 브라우저를 실행하지
않는다. Camofox API는 모든 호스트에서 loopback에만 묶인다.

RustDesk 클라이언트도 세 관리 대상에 선언적으로 배포한다.

| 기기 | 패키지 | 역할 |
|---|---|---|
| MBP | Homebrew RustDesk cask | client + WireGuard 전용 Direct IP host |
| MBA | Homebrew RustDesk cask | client |
| aarch64-linux NixOS server | `pkgs.rustdesk-flutter` | client |

MBP의 Direct IP host는 TCP 21118에서 화면과 입력을 제공한다.
`com.apple/rustdesk` PF anchor는 현재 WireGuard interface의 IPv4 연결만 허용하고,
다른 IPv4 interface와 모든 IPv6 연결을 차단한다. 별도 ID·relay server와 서버
공개키는 없다. 클라이언트는 `<WireGuard 주소>:21118`로 직접 접속한다. 무인 접속
비밀번호는 login Keychain의 `rustdesk-unattended-password` 항목에만 둔다.

## GUI 앱

대부분 nixpkgs가 아니라 Homebrew에서 온다
([0015](decisions/0015-gui-apps-come-from-homebrew.md)). `onActivation.upgrade`가
켜져 있고 모든 cask에 `greedy = true`를 적용하므로, 자체 업데이트 앱과
`version :latest` 앱도 switch에서 갱신한다. 설치 경로가 갈리는 앱은 다음과 같다.

- **Orca** (Stably) — 두 Mac 모두 `stablyai/orca` tap의 cask를 쓴다.
  모든 cask와 마찬가지로 `greedy = true`를 적용해 `darwin-rebuild switch`에서도
  `/Applications/Orca.app`을 업그레이드한다. 서버 모드의 자체 updater는
  `updater-unavailable`이라 그것만으로 최신 버전을 유지하지 않는다. 앱 교체만으로는
  실행 중인 서버가 바뀌지 않으므로, 서버 역할의 Home Manager activation이 실행 버전과
  설치 버전을 비교해 다르면 `orca-serve` LaunchAgent만 재시작한다. PTY를 가진 터미널
  daemon은 그대로 남아 에이전트 세션이 끊기지 않고, 세션이 모두 끝날 때까지 이전
  버전 코드로 돈다 ([0028](decisions/0028-orca-runtime-on-the-server-mac.md)).
  homebrew-cask의 맨 `orca`는 plotly의 무관한 chart renderer다.

- **Camoufox · DeskPad** — Nix가 고정한 macOS 앱이다. Camoufox는 Camofox를 켠
  Mac의 LaunchAgent가 store에서 직접 실행한다. DeskPad는
  `local.camofox.virtualDisplay = true`인 MBP에서만 실행해 1920×1080 Aqua
  가상 디스플레이를 유지한다
  ([0031](decisions/0031-deskpad-virtual-display-on-clamshell-macos.md)).

- **RustDesk** — 두 Mac은 공통 Darwin 구성의 Homebrew cask를 쓴다. aarch64-linux
  NixOS server는 `pkgs.rustdesk-flutter`를 쓴다. 세 기기 모두 client를 갖지만
  WireGuard 전용 Direct IP host는 MBP만 실행한다.

- **KakaoTalk · WireGuard** — 랩탑의 `local.masApps`에 선언하며,
  `modules/mas-apps.nix`가 switch에서 설치·업데이트한다
  ([0016](decisions/0016-mas-only-apps-installed-by-hand.md)).
  App Store에 로그인한 GUI 세션과 해당 계정의 앱 사용 권한이 필요하다.
  조건을 충족하지 못하면 switch가 실패한다. 서버 맥은 WireGuard 앱 대신
  `wireguard-tools`를 루트 데몬으로 돌린다
  ([0029](decisions/0029-wireguard-as-a-daemon-on-the-server-mac.md)).


**1Password 는 나눠 담는다.** `op` CLI는 **모든 기기**에 (`home/common.nix`),
데스크톱 앱은 **랩탑에만** (`modules/roles/darwin-laptop.nix`). `op`는 시스템
통합이 없는 단일 바이너리라 nixpkgs에서 와도 되고, 그래서 `flake.lock`에
고정된다. 데스크톱 앱은 그렇지 않다 — nixpkgs의 darwin 분기는 dmg에서 `.app`만
복사하는데, 1Password 앱은 브라우저 연동과 SSH 에이전트 같은 시스템 통합에
의존하므로 cask로 설치한다.

**헤드리스 서버는 CLI만으로 충분하다.** 데스크톱 앱 없이도 서비스 계정 토큰
(`OP_SERVICE_ACCOUNT_TOKEN`, CLI 2.18.0+)으로 비대화형 인증이 되고, 이것이
1Password가 헤드리스 환경에 문서화해 둔 방식이다. 다만 **SSH 에이전트 기능은
데스크톱 앱을 요구**하므로, 서버에서 1Password의 SSH 에이전트를 쓰려면 그때는
`modules/roles/darwin-server.nix`에 cask를 추가해야 한다 — 그러면 GUI 세션이
필요해진다.

## 코딩 에이전트 — 작업이 있는 곳에서 돈다

`claude-code`, `codex`, `antigravity-cli`(`agy`), `herdr-core`(`hc`), `omp` 다섯을
**모든 기기**에 둔다 (`home/common.nix`). 아래 두 CLI 묶음이 이 층에 있는 이유가
이것이라, 순서상 여기가 먼저다.

`claude-code`, `codex`, `antigravity-cli`는 `llm-agents` 인풋의 캐시된 패키지를 쓴다.
`omp`와 `herdr-core`는 공식 릴리스 바이너리를 직접 설치하므로 상류 빌드를 반복하지 않고
macOS의 Developer ID 서명(`Herdr Core.app` 포함)도 그대로 유지한다. 버전·asset URL·SHA-256은
`pkgs/release-snapshots.json`에 고정되며 `nix run .#update-packages`가 원자적으로
갱신한다. aarch64-darwin과 x86_64-linux·aarch64-linux를 지원한다.

`home/files/omp-background-mode.ts`는 하위 에이전트의 부모 세션 질문·메시지를
허용하고, 전달·깨우기 정책은 OMP 내장 동작에 맡긴다. 결정 브리프를 받는 `ask` 교체는
GPT `/bg` 프로필이 켜진 세션에만 등록하고, 다른 세션은 OMP 기본 `ask`를 쓴다. OMP 19.2부터
확장은 내장 renderer를 가져올 수 없으므로, 교체한 `ask`는 `renderCall`/`renderResult`가
결정 브리프와 답변을 pi-tui 노드로 그리고 `wait`는 확장 도구용 기본 카드로 표시된다. 기존 idle 알림
억제와 비동기 작업·결과 전달 대기 중 `/goal` 자동 재개·완료 차단은 유지한다. GitHub
대기용 shared observer도 그대로 사용한다.

**Orca와 Herdr 데스크톱 앱은 여기 없다.**
- **Orca**는 cask로 맥 둘에 설치한다 — 위 [GUI 앱](#gui-앱)을 보라.
- **Herdr (`herdr-app`)** GUI 앱은 **랩탑(`modules/roles/darwin-laptop.nix`)에만**
  Homebrew `herdr-app` cask로 설치한다(`/Applications/Herdr.app`·`herdr-app` CLI).
  서버 호스트(`bhyoo-macbook-pro`, NixOS `server`)에는 GUI 앱을 두지 않는다.
- **`herdr-core` (`hc`) 서버 데몬**은 서버 역할의 MBP(`home/roles/darwin-server.nix`)가
  로그인된 Aqua 세션에서 LaunchAgent(`herdr-core`)로 상시 실행하고, NixOS 서버(`home/linux.nix`,
  `modules/nixos.nix`의 `linger = true`)는 systemd 사용자 서비스(`herdr-core`)로 띄운다.
  switch 시에는 실행 중인 바이너리가 설치된 번들과 다를 때만 코어를 무중단 재시작(`hc server restart`)한다.
- **`herdr-keep` (`herdr-keepd`, `herdr-keep-client`)** — `pkgs/release-snapshots.json`로
  고정된 `herdr-keepd` 바이너리를 모든 호스트(`home/herdr-keep.nix`)에 설치한다.
  `local.herdrKeep.alwaysOnDaemon` 기본값(`!local.herdrKeep.guiClient`)에 따라
  **서버 호스트**(`bhyoo-macbook-pro`의 `home/darwin.nix` `herdr-keepd` LaunchAgent,
  NixOS `server`의 `home/linux.nix` systemd 사용자 서비스)에서만 상시 백그라운드 데몬을
  실행하고, **랩탑 호스트**(`bhyoo-macbook-air`, `guiClient = true`)에서는 상시 서비스 없이
  `Herdr.app`이 실행 중일 때만 `herdr-keepd serve --daemon --managed-by-app`을 자동 기동·종료한다.
  Mac에서는 `herdrKeepdStableBinary`가 실행 바이너리를 고정 경로(`~/.local/libexec/herdr-keepd/herdr-keepd`)에
  복사하고, 상시 데몬 호스트에서는 런처(`herdr-keepd-serve`)와 불변 네이티브 부모
  바이너리(`~/.local/libexec/herdr-keepd/herdr-keepd-supervisor`, `/usr/lib/libSystem.B.dylib`만
  링크하며 업데이트 시 덮어쓰지 않음)를 함께 설치한 뒤 `herdrKeepdRefresh`가 supervisor 포함
  실행 버전·경로를 맞춰 재시작한다. 따라서 `nixpkgs` 갱신만으로 데몬이 재시작되지 않으며,
  외장 볼륨(`/data`) 탐색용 TCC 전체 디스크 접근 권한도 `herdr-keepd-supervisor`에 한 번만
  허용하면 이후 `herdr-keepd` 버전이 올라가도 영구 유지된다. 랩탑은 `home/roles/darwin-laptop.nix`에서
  `local.herdrKeep.guiClient = true`를 켜 `keep` 레이아웃·테마·모드·Claude/Herdr 훅까지 설치하고,
  서버 호스트들은 기본값(`false`)으로 `--daemon-only` 훅만 동기화한다(`agy`의 `herdr-session` 훅은
  `home/agy.nix`에서 선언).
- **T3 Code** — 랩탑(`modules/roles/darwin-laptop.nix`)은 Homebrew `t3-code`
  cask(`T3 Code (Beta).app`)를 설치한다. 서버 역할의 MBP(`home/roles/darwin-server.nix`)는
  공식 CLI 릴리스(`pkgs.t3code-cli`)와 런처 스크립트(`t3code-serve`)를 각각 고정 경로
  (`~/.local/libexec/t3/t3`, `~/.local/libexec/t3/t3code-serve`)에 복사한 뒤
  `t3code-serve` LaunchAgent로 `t3 serve --port 3773 --lan --base-dir <local.t3code.baseDir>`를
  상시 실행한다(`hosts/bhyoo-macbook-pro/default.nix`는 외장 SSD `/data/data/t3code`를 지정하고,
  `t3` CLI 래퍼는 `T3CODE_HOME` 미설정 시 같은 경로를 기본값으로 쓰며, plist에는 고정 경로만
  두고 스크립트 본문 해시(`restartTriggers`)와 버전·설정 비교(`t3codeServeRefresh`)가 바뀔
  때만 재시작해 `nixpkgs` 갱신만으로 서버가 끊기지 않는다).

`jevify-writing`은 coding agent가 목적지별 초안의 route, claim provenance, revision,
fan-out, BearDrive semantic boundary를 외부 쓰기 없이 검사하는 로컬 validator다.

### BearDrive — 실행 파일은 공통, 동기화 대상은 노드별

`bdrive`를 **모든 기기**에 둔다. nixpkgs에는 아직 없으므로
`pkgs/release-snapshots.json`이 상류 최신 릴리스의 공식 checksum 목록을
보존한다. `nix run .#update-packages`가 스냅샷을 갱신하면
`pkgs/beardrive/package.nix`가 버전과 platform별 hash를 함께 읽어 동일한 공식
release binary를 가져오고, `pkgs/overlay.nix`가 `pkgs.beardrive`로 노출한다.

Nix가 하는 일은 CLI 설치까지다. `bdrive init`은 동기화할 로컬 directory와 hub
project를 고르고 로그인한 뒤 agent hook과 로그인 시 재개할 사용자 service를
등록하는 mutable onboarding이라, 모든 노드에 임의의 folder를 추측해서 실행하지
않는다. 실제 project를 연결할 때 각 노드에서 대상 directory를 정한 뒤 한 번씩
`bdrive init`을 실행한다.

### Agent 지침 — semantic segment를 하네스 기능에 맞게 compile

전역 지침 body는 `home/files/agent-instructions/segments/*.md`에 한 번만 저장한다.
`home/agent-instruction-segments.nix`가 body마다 class, harness scope, order,
description을 선언하고 `home/agent-instructions.nix`가 다음처럼 compile한다.

| class | OMP | Claude Code | Codex | agy |
|---|---|---|---|---|
| `context` | `AGENTS.md` | `CLAUDE.md` | `AGENTS.md` | `always_on` rule |
| `persistent` | `RULES.md` | user rule | `AGENTS.md` fallback | `always_on` rule |
| `onDemand` | ordinary rule | personal skill | personal skill | `model_decision` rule |
| `critical` | `alwaysApply` rule | user rule | `AGENTS.md` fallback | `always_on` rule |
| `personality` | `PERSONALITY.md` | 미지원 | 미지원 | `always_on` rule |

`onDemand`는 생략되어도 필수 prerequisite, 상태 유효성, 대기, 승인, 완료 조건을
우회하지 않는 절차에만 사용한다. 형식상 workflow 단계여도 누락 시 작업을 잘못
완료하거나 merge할 수 있다면 `critical`이다. 필수 reviewer 요청, head 변경에 따른
기존 review 무효화, 재요청, 새 응답 대기처럼 하나의 lifecycle을 이루는 상태 전이는
전체를 `critical` guard가 소유한다.

frontmatter와 fallback copy는 Nix가 생성한다. canonical body에는 target-specific
metadata를 넣지 않으며, workflow와 critical guard는 의미가 겹치지 않는 segment로
나눈다. OMP는 generated policy skill 이름을 무시하고 native rule만 사용하므로 같은
지침이 rule과 skill로 동시에 노출되지 않는다.

agy는 `~/.gemini/config/plugins/nix-managed/` plugin 하나로 받는다
(`home/agy.nix`). rule은 `rules/<순서>-<segment>.md`로 생성하고, agy가 rule 파일을
24,000 byte에서 자르므로 이를 넘으면 평가가 실패한다. skill은
`~/.gemini/config/skills.json`이 `~/.agents/skills`를 직접 가리키므로 OMP와 같은
skill을 보고, rule로 들어간 policy skill만 `exclude`로 뺀다. MCP는
Claude Code와 같은 목록에 Hindsight bridge를 더한다. Camofox는 `browser` subagent의
frontmatter `mcpServers`에만 있어 main agent는 browser 도구를 갖지 않는다. 이
subagent는 `model: flash`(agy 1.5.13 이후 Gemini 4 Hydrogen High)로 실행한다. agy는
plugin 밖을 가리키는 symlink를 거부하므로 activation이 tree를 복사한다.

`browser` subagent는 네 하네스 모두에 있다. 절차는 OMP `agents/browser.md` 하나에서
`lib/browser-agent.nix`가 하네스별 도구 이름과 부모 연락 방식만 바꿔 생성한다.

| 하네스 | 위치 | 모델 |
| --- | --- | --- |
| OMP | `~/.omp/agent/agents/browser.md` | `@browser` 역할(Sonnet 5.5 medium, 대체 Terra 6.1 low) |
| Claude Code | `~/.claude/agents/browser.md` | `sonnet`, effort `medium` |
| Codex | `~/.codex/agents/browser.toml` | `gpt-6.1-terra`, effort `low` |
| agy | plugin `agents/browser/agent.md` | `flash` |

Codex는 agent 파일을 `O_NOFOLLOW`로 열어 symlink면 "agent type is currently not
available"로 실패하므로, `codexBrowserAgent` activation이 표식 줄을 단 복사본을 설치한다.
Claude Code와 Codex의 main agent는 Camofox MCP를 직접 갖지만, 지침이 browser 작업을
이 subagent에 맡기게 한다.

CLI 사용자 설정(`~/.gemini/antigravity-cli/settings.json`)은 `home/agy.nix`에서
Home Manager의 `programs.antigravity-cli`(`mutableSettings = true`)로 병합 관리한다.
공유 UI, 기본 모델(`model = "Orchestrator (Neon)"`), 편의·자율 실행 기본값
(`altScreenMode = "default"`, `clearScrollbackOnResize = false`,
`useTerminalCursor = true`, `pickerGrouping = "grouped"`,
`showFeedbackSurvey = false`, `showTips = false`, `notifications = true`,
`agentMode = "accept-edits"`, `toolPermission = "always-proceed"`,
`allowNonWorkspaceAccess = true`)과 상태 표시줄·창 제목 명령
(`statusLine`의 `stack_with_default = true` 설정으로 기본 상태 바의 플래시·단축키
힌트·모드·모델 표시를 유지하면서 아래에 Powerlevel10k 스타일 스크립트
`home/agy/statusline.sh`로 중복 없는 경로·비용·토큰·컨텍스트·서브에이전트 정보를
표시하고, `title`은 에이전트 상태·디렉터리·대화 제목 스크립트
`home/agy/title.sh`를 실행)만 덮어써서 실행 중 바꾸는 `model` 오버라이드나
`trustedWorkspaces`를 유지하며, `altScreenMode = "default"`와
`clearScrollbackOnResize = false`로 대체 화면 전용 휠 가속과 리사이즈 시 스크롤백
초기화를 피하고 대화창 스크롤을 터미널 기본 스크롤백에 맡긴다. 또한
`permissions.deny`로 `~/.ssh`·`~/.gnupg` 쓰기와 `~/.gnupg/private-keys-v1.d`·
`~/.config/sops/age` 읽기/쓰기를 차단하되 `allow`/`ask`는 비워 런타임 허용 규칙을
보존한다. 함께 `home/agy-launcher.nix`가
`/bin/sh` 런처로 현재 작업 디렉터리(논리/물리)와 `--add-dir`을 세션 전용
`--settings`의 `trustedWorkspaces`에 병합해 새 디렉터리·워크트리에서 신뢰
확인창을 건너뛰며, `AGY_NO_AUTO_TRUST=1`로 이 동작을 끌 수 있다.

Hindsight 범위는 `lib/hindsight.nix` 하나로 정하고 OMP 설정과 agy bridge
(`pkgs/agy-hindsight`)가 같이 읽는다. project마다 bank를 따로 쓰며(`omp-<primary checkout
이름 소문자>`), tag나 전역 memory는 쓰지 않는다. bridge는 대화의 첫 model 호출 때 mental model과 recall을
system message로 넣고, 사용자 turn 3번마다 대화 전체를 대화 id를 document id로 저장하며,
MCP `recall`/`retain`/`reflect`는 client의 MCP root로 project를 정한다. subagent
대화와 다른 agent가 띄운 실행(`PI_SESSION_FILE` 또는 `ANTIGRAVITY_AGENT=1`)에서는
memory를 끄고, 필요하면 `AGY_NESTED_MEMORY=1`로 켠다.

OMP·Claude rule과 shared·Claude skill의 managed-name registry는 기본 XDG state
경로인 `~/.local/state/nix-managed-agent/` 아래 target별 파일에 저장한다.
registry를 discovery·동기화 대상 tree와 분리하고, 이전 generation의 Nix-owned
이름만 교체하므로 mutable user rule과 skill은 보존된다.
현재 배포 노드의 네 target에는 legacy in-tree registry가 없다. 따라서 관련 branch는
live migration 경로가 아니라 과거 또는 수동 상태를 위한 defensive compatibility
no-op이다. 해당 상태에서는 공유 tree `~/.agents/skills`의 marker를 삭제
대상 선택에 사용하지 않는다. 그 밖의 OMP·Claude rule과 Claude skill
registry는 cleanup seed로 사용할 수 있으며, registry가 없던 구형 OMP
`rsync --delete` 상태는 명시적인 마지막 구형 rule 이름 목록을 fallback으로 사용한다.

### Agent Skills — 검토한 공개 소스와 local source를 Nix가 배포

`home/agent-skills.nix`는 검토한 공개 skill repository를 `flake = false` input으로
받고 `flake.lock`의 revision을 모든 노드에 동일하게 배포한다. repository-owned
regular skill은 `home/skills/<name>/SKILL.md`에서 읽고, `onDemand` policy segment는
Nix가 SKILL frontmatter를 생성한다.

`destination-aware-writing`은 코딩 작업의 사실 기록을 GitHub PR, Linear, BearDrive,
업무 보고서로 목적지별 변환하는 repository-owned skill이다. `jevify-writing`은
외부 쓰기 없이 목적지·revision·claim provenance·fan-out·BearDrive renderer 경계를
결정적으로 검사한다. 실제 BearDrive onboarding과 sync 대상은 여전히 각 노드에서
사용자가 선택한다.

모든 regular skill과 applicable policy skill은 `~/.agents/skills/<name>`과
`~/.claude/skills/<name>`에 각각 복사된다. 전자는 OMP와 Codex가 사용하고,
후자는 Claude Code의 native personal skill tree다.
target별 managed-name registry가 이전 generation에서 제거할 Nix-owned name만
정리하므로 사용자 소유 skill은 보존된다. 목록과 업데이트 절차는
[운영](operations.md#nix-관리-agent-지침과-skills-모든-노드)에 있다.

## 관측 CLI — 에이전트가 직접 조회하게

`tempo-cli`, `promtool`, `sentry`, `posthog-cli`, `axiom`, `langfuse` 여섯을
**모든 기기**에 둔다 (`home/common.nix`). 코딩 에이전트가 대시보드 스크린샷을 받는
대신 텔레메트리를 직접 질의하라고 두는 것이라, `claude-code` 와 같은 층에 있다 —
에이전트는 작업이 있는 곳에서 돈다.

`promtool`과 `tempo-cli`는 nixpkgs package의 다른 output 또는 잘라낸 변형이고,
나머지 넷은 `pkgs/`에서 직접 패키징한다.

- **`promtool` 은 `pkgs.prometheus` 에 없다.** 상류가 `moveToOutput bin/promtool
  $cli` 로 별도 출력에 옮겨 두어서, `pkgs.prometheus` 를 설치하면 서버와 `migrate`
  만 들어오고 정작 원한 도구는 안 들어온다. `pkgs.prometheus.cli` 로 집는다.
- **`tempo-cli` 는 잘라서 쓴다.** nixpkgs 의 `tempo` 는 `subPackages` 로 명령
  넷을 모두 빌드하는데 셋은 여기서 돌리지 않는 트레이스 저장소의 서버 쪽이다.
  `cmd/tempo-cli` 만 남기면 클로저가 237 MiB 에서 72 MiB 로 줄고, 서버로 읽히는
  `tempo` 라는 이름의 바이너리가 PATH 에서 빠진다 (`pkgs/overlay.nix`).
- **`sentry` 는 `getsentry/cli`다.** 공식 release metadata에서 현재 플랫폼의
  standalone binary와 SHA-256을 함께 선택한다.
- **`axiom` 은 `axiom-cli` 가 아니다.** 바이너리 이름이 `axiom` 이다. attribute 는
  여기 있는 다른 CLI 옆에서 찾을 수 있게 `axiom-cli` 로 두었다.

`langfuse` 는 nixpkgs 에 없어서 직접 담았다. nixpkgs 의 `langfuse` attribute 는
파이썬 SDK 이고 그 안에는 실행 파일이 없다 — 아래 [`pkgs/`](#pkgs) 를 보라.

`cloudflared` 도 같은 목록에 둔다. Runbear 의 Tempo, Thanos, Grafana, Argo CD 는
Cloudflare Access 뒤에 있고, 11/14 사고 뒤로 WARP 에 연결된 기기라도 사용자별
Access JWT 가 없으면 통과하지 못한다. `cloudflared access login` 이 그 JWT 를
`~/.cloudflared` 에 캐시하고, `promtool` 과 `curl` 은 셸 내장 `printf` 로 만든 파일
디스크립터를 통해 `cf-access-token` 헤더로 보낸다. 명령 인자에 JWT 가 드러나는
`tempo-cli --header` 와 `cloudflared access curl` 은 쓰지 않는다. 토큰은 파일에만
두고 키체인에 넣지 않으므로 키체인 승인 창이 뜰 일이 없다. WARP 가 없는 NixOS
server 에서는 이 흐름이 통하지 않는다. 호출 방법은 에이전트 지침의 Runbear
세그먼트(`home/files/agent-instructions/segments/runbear.md`)에 있다.

## 서비스 CLI — 읽는 것에서 하는 것으로

`cf`, `wrangler`, `stripe`, `gws`, `argocd`는 모든 노드의 같은 자리에 둔다(`home/common.nix`).
관측 CLI가 "무슨 일이 있었는지"를 읽는 쪽이라면 이쪽은 에이전트가 실제로
**손을 대는** 쪽이다 — Worker를 배포하고, 결제 이벤트를 찾고, 캘린더를 읽는다.
브라우저 자동화는 별도 CLI가 아니라 모든 호스트의 Camofox MCP가 담당한다.
NixOS server에는 별도 Chrome/Chromium 패키지를 설치하지 않는다.

이름이 다른 셋에는 다음 주의가 필요하다.

- **`gws`가 구글 워크스페이스 CLI다.** 상류 이름은 `@googleworkspace/cli`인데
  설치되는 바이너리는 `gws`이고, nixpkgs의 attribute도 `gws`다.
  `google-workspace-cli` 같은 attribute는 없다. 구글 저장소에 있지만
  "officially supported Google product가 아니다"라고 스스로 명시한다.
- **`stripe-cli`가 설치하는 바이너리는 `stripe`다.**
- **`cf`는 `cloudflare-cli`가 아니다.** Cloudflare의 공식 API·Workers CLI는
  `cf` attribute이고(`cf`와 `cloudflare` 바이너리 제공), `pkgs/overlay.nix`가
  `cloudflare/cf`의 최신 GitHub release 태그를 직접 따라간다. nixpkgs의
  `cloudflare-cli`는 무관한 서드파티 `cfcli`다.
- **`wrangler` 는 클로저가 774 MiB 다.** 상류가 `workerd` 와 여러 플랫폼용
  `esbuild` 를 함께 담기 때문이고, 잘라낼 `subPackages` 같은 손잡이가 없다.
  `cache.nixos.org` 에서 그대로 받아오니 빌드 시간은 들지 않는다.

## 개발 도구 — 맥에만 있다

위의 두 CLI 묶음은 **모든 기기**에 있지만, 컴파일러와 개발 도구는 맥에만 둔다
(`home/darwin.nix`). 리눅스 서버는 서비스를 돌리는 기계라 컴파일할 것이 없다.

**언어 툴체인** — `go`, `nodejs_latest` + `pnpm`, `bun`, `uv`. Rust는 서버 맥에만
공식 최신 stable 통합 toolchain으로 설치한다(`home/roles/darwin-server.nix`). 해당
toolchain 하나가 `rustc`, `cargo`, `rustfmt`, Clippy, `rust-analyzer`, `rust-src`,
`wasm32-unknown-unknown`, `wasm32v1-none`을 함께 제공한다.

- **`go`와 Python은 nixpkgs의 기본 패키지를 따른다.** Node는 LTS 계열에 묶지 않고
  `nodejs_latest`로 nixpkgs가 제공하는 최신 Current 안정 버전을 선택한다.
  실제 버전은 `flake.lock`이 고정하며, update-packages 후 switch에서 바뀐다.
- **pnpm 은 Corepack 에 맡기지 않고 패키지로 넣는다.** `corepack enable` 은 Node
  설치 디렉터리 안에 shim 을 쓰는데 여기서는 그게 읽기 전용 스토어 경로다. 게다가
  그 뒤로 받아오는 버전은 프로젝트의 `packageManager` 필드가 런타임에 정한다 —
  rustup 을 쓰지 않는 것과 정확히 같은 이유다. nixpkgs 패키지는 자기 `nodejs-slim`
  을 들고 오므로 위의 사용자용 Node 선택과는 독립적이다.
- **bun도 nixpkgs 그대로가 아니다.** `pkgs/overlay.nix`가 release snapshot의
  공식 바이너리를 선택하고 update-packages가 버전과 hash를 함께 갱신한다.
  Node와 Bun은 같은 `package.json`을 읽지만 서로를 대체하지 않는다.
- **Rust는 nixpkgs의 개별 패키지를 조합하지 않는다.** `rust-overlay-source`를
  non-flake source로 잠그고 `rust-bin.stable.latest`를 선택한다. update-packages가
  source revision을 갱신하면 선택되는 stable toolchain도 갱신된다.
  컴파일러, Cargo, 포매터, LSP와 표준 라이브러리 target은 같은 공식 release
  manifest에서 나오며, `rustup`은 설치하지 않는다.
- **uv 옆에 파이썬 인터프리터가 없는 건 빠뜨린 게 아니다.** uv 가
  `~/.local/share/uv` 밑에 자기 standalone CPython 을 받아 거기에 virtualenv 를
  만든다. 그건 의도적으로 nix 바깥이고 — 프로젝트마다 다르고 `pyproject.toml` 을
  따라 움직이니 시스템 클로저에 있을 것이 아니다 — 대신 이 설정이 놓지 않은
  바이너리가 생긴다는 뜻이기도 하다. 평범한 relocatable macOS 빌드라 NixOS 와
  달리 그냥 실행된다.

**린터 둘** — `golangci-lint`, `hadolint`. 둘 다 설정을 들고 오지 않는다.
프로젝트의 `.golangci.yml` 과 지목된 Dockerfile 을 읽을 뿐이라 이 레포에 넣을
것이 없다. 각각 하나가 아니라 묶음이라는 점이 같다 — golangci-lint 는 govet ·
staticcheck · errcheck 를 포함한 수십 개를 한 바이너리로 돌리고, hadolint 는 모든
`RUN` 본문을 ShellCheck 에 넘긴다 (그래서 결과가 `DL` 과 `SC` 두 접두사로 나온다).

**하나만 미리 알아둘 것: 핀 된 golangci-lint 는 2.x 다.** v1 형식의
`.golangci.yml` 은 무시되거나 부분 동작하는 게 아니라 실행 자체가 멈춘다 —
린트가 아니라 `unsupported version of the configuration` 이 나온다.
`golangci-lint migrate` 가 제자리에서 변환한다.

**쿠버네티스·클라우드** — `k9s`, `stern`, `kubernetes-helm`, `google-cloud-sdk`,
`terraform`. 셋은 이름이 함정이다.

- **`gcloud` 라는 attribute 는 없다.** `google-cloud-sdk` 의 mainProgram 이다.
  그냥 담으면 CLI 뿐인데, GKE 가 CLI 이상을 요구하는 유일한 항목이다 — 쿠버네티스가
  1.26 에서 in-tree GCP auth provider 를 뺐기 때문에 `gcloud container clusters
  get-credentials` 가 쓴 kubeconfig 는 외부 자격증명 플러그인을 지목한다.
  `gke-gcloud-auth-plugin` 이 PATH 에 없으면 kubectl 과 k9s 가 `no Auth Provider
  found` 로 죽는데, 이 메시지는 gcloud 도 플러그인도 언급하지 않는다. 구글의
  안내는 `gcloud components install` 이고 그건 패키지 자기 디렉터리에 쓰므로
  읽기 전용 스토어에서는 불가능하다. `withExtraComponents` 가 선언적인 형태이고,
  컴포넌트를 패키지 안에 빌드해 넣는다.
- **`helm` 은 전혀 다른 프로그램이다.** 0.9.0 짜리 GPL-3.0 도구로 쿠버네티스와
  무관하다. 차트 매니저는 `kubernetes-helm` 이고, 그런데 그것의 mainProgram 도
  `helm` 이라 잘못 담아도 조용히 설치되고 실행할 때만 이상해 보인다.
- **`stern` 은 k9s 의 빈자리다.** 정규식으로 여러 파드·컨테이너의 로그를 한꺼번에
  따라가는 쪽이라 k9s 가 어색한 딱 그 일을 한다. 둘 다 kubeconfig 를 스스로 읽으니
  여기에 클러스터 설정은 없다. 참고로 이 기계들의 `kubectl` 은
  `/usr/local/bin/kubectl` — nix 바깥에서 온 것이다. k9s 는 그걸 부르지 않지만,
  부르는 무언가는 핀 된 버전이 아니라 그쪽을 잡는다.

`terraform` 은 unfree 라 `modules/common.nix` 의 predicate 를 탄다.
`home-manager.useGlobalPkgs` 가 켜져 있어 시스템 패키지와 같은 규칙이 적용된다.

**플랫폼 CLI** — `gh`, `slack-cli`, `ntn`은 `home/common.nix`에서 **모든 기기**에,
`vercel-cli`는 `home/darwin.nix`에서 맥에만 둔다. `gh`는 키체인이나 `GH_TOKEN`,
`vercel-cli`와 `ntn`은 자체 로그인(`ntn login`)을 사용한다. Runbear Slack 자동화는 전역 critical
지침에 따라 `slack` CLI와 Keychain의 `slack:isacbear` /
`isac@runbear.io` 자격증명만 사용한다. `gh`는 HTTPS 위의 REST API를 쓰므로
`git`이 push하는 SSH 자격증명과 별개다. `slack-cli`, `vercel-cli`, `ntn`은
nixpkgs에서 그대로 오지 않는다 — 아래 [`pkgs/`](#pkgs) 를 보라.

## 키보드와 트랙패드

모디파이어 회전은 `modules/keyboard.nix`에 hidutil로 들어 있다
([0008](decisions/0008-hidutil-not-karabiner.md)).

```
fn → left command → left option → left control → fn
right command → F18 → (단축키 60) 이전 입력 소스 선택 = 한/영
```

단축키는 `modules/keyboard.nix`가 activation 때 넣는다
([0009](decisions/0009-hangul-toggle-via-f18.md)).

| id | 기능 | 값 |
|----|------|-----|
| 60 | 이전 입력 소스 선택 (한/영) | F18 |
| 64 | Spotlight | ⌥Space |
| 79 / 80 | 이전 스페이스 / 느린 변형 | ⌘⌥← / ⌘⌥⇧← |
| 81 / 82 | 다음 스페이스 / 느린 변형 | ⌘⌥→ / ⌘⌥⇧→ |

`⌘⇧A` 와 `⌘⇧M` 은 symbolic hotkey나 App Shortcut이 아니라 Terminal이 macOS
Services에 등록한 “man 페이지 인덱스 검색”과 “man 페이지 열기”다. `pbs -dump`에서
각각 대문자 A와 M 기본값을 확인할 수 있지만, 이 출력은 비활성화 후에도 앱이 선언한
기본값을 계속 보여 주므로 유효 상태 검사는 아니다. System Settings가 사용하는
AppKit service action에서 두 항목의 Services 메뉴와 context menu 상태가 모두 꺼진
것을 확인했다. activation은 같은 `pbs.NSServicesStatus`에 `enabled_*`와
`presentation_modes`를 비활성화하고 `pbs -flush`로 캐시를 갱신한다. 전역
`NSServicesStatus`나 `NSUserKeyEquivalents`, 상주 프로세스, 키 이벤트 가로채기는
사용하지 않는다.

id의 의미는 추측이 아니라 macOS 자신의 표에서 확인한 것이다 —
`KeyboardSettings.appex/Contents/Resources/ko.lproj/DefaultShortcutsTable.xml`이
79를 "Move to previous space", 81을 "Move to next space"로 적고 각각
`slow_sybmolichotkey`로 80, 82를 짝지어 둔다. 느린 변형은 같은 조합에 shift를 더한
것이라 한쪽만 바꾸면 짝이 어긋난다.

UserKeyMapping 값은 64비트다. 상위 32비트가 HID usage page, 하위가 usage다.
키보드/키패드는 page 0x07이고, **fn만 애플 벤더 top case page 0xFF에 있다**
(`0xFF00000003`).

**fn이 command가 되면서 F1–F12의 미디어 기능은 물리적 왼쪽 control로 옮겨간다.**
회전 후 그 키가 fn을 보내기 때문이다. `com.apple.keyboard.fnState = true`와 짝이다.

Caps Lock 은 Caps Lock 으로 두고 한/영은 오른쪽 command 가 맡는다
([0010](decisions/0010-caps-lock-stays-caps-lock.md)). Esc 아래 키의 ₩ 는
[0011](decisions/0011-won-sign-fixed-at-insertion.md) 에서 백틱이 된다.

스페이스는 만들어진 순서를 유지한다 (`dock.mru-spaces = false`). 기본값은 최근 사용
순으로 재배열하는 것인데, 방금 단축키로 이동한 스페이스가 그 아래에서 자리를 옮겨
버린다.

데스크탑에는 아무것도 두지 않는데, 이건 **주인이 둘**이다. 아이콘은 Finder가 그리고
위젯은 WindowManager가 그려서, 한쪽만 꺼서는 다른 쪽이 남는다.

- Finder: `CreateDesktop = false`가 파일을 포함해 모든 아이콘을 숨긴다.
  `Show*OnDesktop` 네 개는 어떤 볼륨을 보일지 정하는 것이라 아이콘을 다시 켜더라도
  비어 있도록 함께 꺼 둔다.
- WindowManager: `StandardHideWidgets`, `StandardHideDesktopIcons`. Stage Manager는
  같은 토글을 따로 들고 있어서 `StageManagerHideWidgets`, `HideDesktop`도 같이 끈다.

트랙패드는 `modules/darwin.nix`에서 세 손가락 끌기를 켜고, 충돌하는 세 손가락
스와이프 제스처를 네 손가락으로 옮긴다. nix-darwin이 `com.apple.AppleMultitouchTrackpad`와
`com.apple.driver.AppleBluetoothMultitouch.trackpad` 양쪽에 쓰므로 내장 트랙패드와
Magic Trackpad가 모두 적용된다.

`system.defaults` 의 plist 는 쓰기만 해서는 반영되지 않으므로 `modules/keyboard.nix`
가 activation 끝에 `activateSettings` 를 직접 부른다
([0012](decisions/0012-call-activate-settings-directly.md)).

## 터미널 Ghostty

랩탑의 터미널 ([0013](decisions/0013-ghostty-because-config-is-a-file.md)).
quake 스타일 드롭다운이 내장이고, 전역 단축키에는 **접근성 권한**이 필요하다 —
선언으로 없앨 수 없는 한 번의 GUI 단계다.

| 키 | 동작 |
|---|---|
| `F12` | 드롭다운 토글 (전역) |
| `⌘⌥T` | 일반 창 (전역). `new_window`는 포커스가 없으면 앱을 앞으로 가져오므로 "실행"도 겸한다 |
| `⌘⌥D` / `⌘⌥R` | 하단 / 우측 분할 |
| `⇧⌥W` / `⇧⌥A` / `⇧⌥S` / `⇧⌥D` | 위 / 왼쪽 / 아래 / 오른쪽 분할로 이동 (WASD) |

이동은 WASD, 분할은 방향의 첫 글자를 따르므로 `⌘⌥D`(아래로 분할)와
`⇧⌥D`(오른쪽으로 이동)에서 같은 글자가 다른 방향을 가리킨다.

폰트는 `nerd-fonts.jetbrains-mono` + `nerd-fonts.d2coding` 폴백 체인이다. darwin에서
home-manager는 `home.packages`의 폰트를 `~/Library/Fonts/HomeManager`로 rsync한다.
패밀리 이름은 각각 `JetBrainsMono Nerd Font` 와 `D2CodingLigature Nerd Font` 이고,
같은 패키지의 NL·Mono 변형은 별도 패밀리다. D2Coding 은 한글 글자 폭이 ASCII 의
정확히 두 배라 터미널 격자가 안 깨진다.

`xterm-ghostty` terminfo 를 sudo·ssh 너머까지 옮기는 방법은
[0014](decisions/0014-xterm-ghostty-terminfo.md).

## `pkgs/`

`pkgs/overlay.nix`는 nixpkgs에 없는 package와 이 저장소가 다른 형태로 쓰는
attribute를 한곳에 모은다. 따라서 모듈은 이 디렉터리의 경로를 알 필요 없이
`pkgs.posthog-cli`, `pkgs.camofox-browser`처럼 참조한다.

| attribute | 출처 | 메모 |
|---|---|---|
| `posthog-cli` | GitHub release binary | `@posthog/cli` 릴리스 태그의 최신 platform binary |
| `axiom-cli` | GitHub release binary | 바이너리 이름은 `axiom` |
| `langfuse-cli` | npm 타르볼 | dependency가 없는 published CLI |
| `vercel-cli` | npm platform binary | 현재 플랫폼의 `vc-native` 패키지 |
| `beardrive` | GitHub release binaries | snapshot이 보존하는 platform별 공식 checksum |
| `omp-bin` | GitHub release binary | 공식 standalone `omp`; 상류 Rust·Bun 빌드 생략 |
| `omo` | GitHub release binary | OmO Native 공식 standalone `omo`; 업그레이드는 Nix가 맡으므로 자체 업데이트 알림을 끈 wrapper로 설치. Sustainable Use License라 unfree 허용 목록에 둔다 |
| `sentry` | GitHub release binary | getsentry/cli의 현재 platform binary |
| `grok-cli` | x.ai/cli stable zstd | Grok Build의 `grok`. macOS 바이너리는 Developer ID 서명을 유지한다. Homebrew의 정규식 `grok`가 아니다 |
| `slack-cli` | GitHub release binary | nixpkgs의 동명 attribute를 갈아끼운다 |
| `ntn` | ntn.dev release archive | Notion CLI; 상류 설치 스크립트와 같은 target별 archive·`.sha256` |
| `supabase-cli` | GitHub release binary | nixpkgs보다 최신인 상류 릴리스를 따라간다. 바이너리 이름은 `supabase`. macOS에서는 토큰을 `/usr/bin/security`로만 읽는 래퍼다(ADR 0033) |
| `t3code-cli` | GitHub release binary | `pingdotgg/t3code` 최신 안정판의 `t3` CLI 및 웹 클라이언트 번들. nixpkgs Electron 앱 `t3code`와 분리 |
| `argocd` | GitHub release binary | nixpkgs보다 최신인 Argo CD 릴리스의 공식 CLI 바이너리 |
| `bun` | GitHub release binary override | 잠긴 nixpkgs보다 최신인 동안만 override |
| `cf` | GitHub release source override | `cloudflare/cf`의 최신 릴리스 태그와 `pnpmDeps` 해시를 추적 |
| `tempo-cli` | nixpkgs override | `subPackages`를 하나로 줄인다 |
| `camoufox` | GitHub release archive | aarch64-darwin·aarch64-linux browser core |
| `camofox-browser` | Git source + npm lock | source revision과 dependency lock을 함께 추적 |
| `omp-plugins` | Git source + upstream npm lock | plugin version과 OMP registry를 같은 source snapshot에서 생성 |
| `camofox-url-handler` | 로컬 Objective-C/Cocoa | HTTP/HTTPS URL을 관리 Camofox API에 전달 |
| `deskpad` | GitHub app zip | aarch64-darwin virtual display |
| `displayplacer` | GitHub release binary | aarch64-darwin display layout tool |

GTK2 Vim의 이미지 기능 컴파일 오류에는 릴리스된 9.2.1170의
[공식 수정](https://github.com/vim/vim/commit/ace29011a11bfafca7f67b4761c9d391eda58cd0)
([PR #21463](https://github.com/vim/vim/pull/21463)) 중 `src/feature.h`와 `src/gui.h` 변경만
영향 버전인 9.2.1161 이상·9.2.1170 미만에 백포트한다. 소스 버전과 patchlevel은
그대로 유지하며 `src/version.c`는 바꾸지 않는다. 상류 수정이 포함된 버전으로 갱신되면
패치는 적용하지 않는다.
GTK2 GUI·클립보드·huge 기능과 터미널 kitty/sixel 이미지는 유지하고,
GTK2가 지원하지 않는 GUI 이미지 경로(`FEAT_IMAGE_GUI`)만 비활성화한다.

Darwin의 `mold-unwrapped` 3.0.0 설치 오류에는 `postInstall`에서 macOS가 빌드하지
않는 `mold-wrapper.so`(`LD_PRELOAD`용 preload 라이브러리) 이동 단계만 제거한다.
상류가 Darwin 조건 분기를 넣으면 문자열 치환은 무해한 no-op이 되어 상류 derivation과
같은 store 경로를 유지하며, Linux는 처음부터 상류 derivation과 바이너리 캐시를
그대로 쓴다.

Git branch 기반 source는 `flake = false` input으로 두어 revision과 dependency
lock을 `flake.lock`에 고정한다. release API, npm `latest`, 공식 checksum처럼
내용이 같은 URL에서 바뀌는 응답은 flake input으로 삼지 않는다.
`nix run .#update-packages`가 필요한 안정 필드만
`pkgs/release-snapshots.json`에 원자적으로 기록한 뒤 Git source input도
갱신한다. 이 소스 갱신 단계가 실패하면 snapshot·`flake.nix`·`flake.lock`을 원복한다.
하위 GitHub 입력 override는 선택된 상위 flake의 lock과 같은 revision·내용을
유지하도록 생성한다. OMP plugin registry는 각 source의 `package.json` version에서
만들어지며, pi-codegraph의 누락된 npm integrity는 선택된 source lock에 맞춘
`npmSourceOverrides` snapshot으로 보완한다.
CLI 패키징 결정과 각 패키지의 함정은
[0019](decisions/0019-package-from-published-artifacts.md), Camofox 쪽 결정은
[0031](decisions/0031-deskpad-virtual-display-on-clamshell-macos.md)에 있다.
모든 호스트의 custom package output과 로컬에서 빌드하는
`camofox-url-handler`는 [Cachix로 올린다](operations.md#캐시-푸시).
`camoufox`, `camofox-browser`, `deskpad`, `displayplacer`, `t3code-cli`는 고정한 상류
artifact를 다시 포장하므로 제외한다.

## 이 레포를 패키지 저장소로 쓰기

`pkgs/` 는 내부용으로만 쓰이지 않고 **플레이크 출력으로 노출**된다. 다른 기기나
다른 사람이 디렉터리를 복사하는 대신 인풋으로 가져갈 수 있게 하려는 것이다.

```nix
inputs.bhyoo.url = "git+https://github.com/isac322/nix-config.git?shallow=1";
# 이후
nixpkgs.overlays = [ inputs.bhyoo.overlays.default ];
# 또는
environment.systemPackages = [ inputs.bhyoo.packages.${system}.posthog-cli ];
```

`overlays.default` 와 `packages.<system>` 둘 다 `pkgs/overlay.nix` **같은 파일**을
읽는다. 여기 있는 설정들도 같은 파일을 import 하므로 정의가 둘로 갈라져 어긋날
일이 없다. 공통 패키지는 `aarch64-darwin`, `aarch64-linux`, `x86_64-linux` 셋에
제공하고, Camofox의 macOS package output은 `packages.aarch64-darwin`에만 제공한다.

Nix 에서 "저장소" 는 AUR 처럼 중앙 집중이 아니다. 레포가 이 두 출력을 갖는 순간
그것이 곧 패키지 저장소이고, 등록 절차도 심사도 없다. 남이 **발견**하게 하려면
그때 [NUR](https://github.com/nix-community/NUR) 의 `repos.json` 에 PR 을 올리면
되는데, NUR 은 코드를 담지 않고 레포 목록만 관리한다.
