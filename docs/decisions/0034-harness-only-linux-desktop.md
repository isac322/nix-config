# 0034. 리눅스 데스크톱은 하네스만 받는다

**결정** — `bhyoo-desktop`(Manjaro)은 standalone Home Manager로 코딩 에이전트 하네스만
받는다. OS, 셸, 앱은 배포판이 관리한다.

- `home/harness.nix`가 지침, 스킬, MCP, 플러그인, 에이전트 설정을 갖는다. 모든 기기가
  같은 파일을 import하므로 한 번 고치면 전부에 반영된다.
- 에이전트 본체와 Camofox는 `/usr/bin`의 배포판 패키지를 쓴다. launcher는 다른 기기와
  같은 것을 쓰고 실행 대상만 바꾼다.
- 비밀은 KWallet에 두고 Secret Service API(`secret-tool`)로 읽는다. 항목 이름은 macOS
  Keychain과 같다.

## 왜 `home/common.nix`를 쓰지 않나

`common.nix`는 zsh, git, vim과 CLI 수십 개까지 선언한다. 배포판이 이미 관리하는 것과
겹치고, 이 기기에서 원하는 것은 하네스뿐이다.

## 왜 Codex 설정만 `/etc` 링크를 만드나

다른 기기는 Codex의 시스템 계층 `/etc/codex/config.toml`에 공통 설정을 두고
`~/.codex/config.toml`은 Codex가 쓰게 둔다. Home Manager는 `/etc`에 쓸 수 없다. 사용자
파일에 병합하면 계층이 달라지고 Codex가 쓰는 상태와 섞이므로, root 소유 링크를 한 번
만들어 같은 계층을 유지한다.

## 알려진 차이

배포판의 Camofox에는 `pkgs/camofox-browser`의 패치가 없다.

- `camofox_type`에 `textFile`이 없어 비밀번호는 사용자가 브라우저 창에서 직접 넣는다.
- 세션 격리가 약해 여러 에이전트를 동시에 쓰면 서로의 탭이 보일 수 있다.

`herdr-keep`의 UI 모드는 이 기기에서 자체 설치본을 쓰며 이 레포가 관리하지 않는다.
