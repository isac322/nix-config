# nix config

`bhyoo`의 기기 전부를 담는 단일 flake. macOS 두 대와 NixOS 서버 한 대, 그리고
코딩 에이전트 하네스만 받는 Manjaro 데스크톱 한 대.

레포를 하나로 두는 이유는 `flake.lock` 이다 — lock 하나가 nixpkgs 리비전부터
home-manager, llm-agents 까지 전부 고정한다
([0001](docs/decisions/0001-single-repo-single-lock.md)).

## 이미 올라간 기기에서

```sh
# 맥 (해당 기기에서). 기기 이름을 칠 일이 없다
sudo darwin-rebuild switch --flake ~/nix-config
sudo darwin-rebuild switch                      # 레포가 /etc/nix-darwin 일 때

# 서버 (해당 기기에서)
sudo nixos-rebuild switch --flake ~/nix-config#server

# 서버 (맥에서 원격으로). --build-host 를 같이 주는 것이 핵심이다:
# 맥은 aarch64-darwin 이라 aarch64-linux 파생물을 realise 할 수 없다.
nixos-rebuild switch --flake ~/nix-config#server \
  --target-host root@server --build-host root@server
```

맥이 이름을 안 받는 것은 `darwin-rebuild` 가 `scutil --get LocalHostName` 을
속성 이름으로 쓰기 때문이다 — 그래서 [부트스트랩 3번](#맥)이 이름을 세운다
([0005](docs/decisions/0005-hostname-selects-the-configuration.md)).
`nixos-rebuild` 는 이 편의가 없어서 서버만 `#server` 를 붙인다.

레포 경로는 기기마다 달라도 된다. flake 경로는 `--flake` 로 지정하는 값일 뿐이라
설계에 영향이 없다.

## 새 기기에 올리기

선언적으로 되지 않는 부트스트랩이 남아 있다.

### 맥

1. **Determinate Nix 설치.** nix-darwin 모듈은 설치해주지 않는다.
   <https://install.determinate.systems/determinate-pkg/stable/Universal>
2. **레포 clone.**
3. **호스트명을 이 기기의 flake 속성 이름으로 맞춘다.** 이 이름이 어느 설정을
   고를지의 입력이다 — 안 맞으면 그냥 실패한다. 목록은 레포가 갖고 있으므로 물어보면
   된다.
   ```sh
   nix eval --json .#darwinConfigurations --apply builtins.attrNames
   NAME=<위 목록에서 이 기기>
   sudo scutil --set ComputerName  "$NAME"   # 공유 화면에 보이는 이름
   sudo scutil --set LocalHostName "$NAME"   # Bonjour, .local — 이게 결정한다
   sudo scutil --set HostName      "$NAME"   # 셸 프롬프트, hostname(1)
   ```
   셋 중 `LocalHostName` 만 설정 선택에 관여하지만, 셋이 갈라져 있으면 나중에
   기계를 헷갈리므로 같이 세운다
   ([0005](docs/decisions/0005-hostname-selects-the-configuration.md)).
4. **바이너리 캐시 부트스트랩** (선택, 강력 권장). 첫 `switch`는 `nix.custom.conf`가
   적용되기 전에 빌드한다. 건너뛰면 `omp`를 소스에서 빌드한다 — Rust 툴체인 + zig
   461 MiB를 받고 cargo vendor부터 전부 컴파일한다.
   ```sh
   printf '\nextra-substituters = https://cache.numtide.com\nextra-trusted-public-keys = niks3.numtide.com-1:DTx8wZduET09hRmMtKdQDxNNthLQETkc/yaX7M4qK0g=\n' \
     | sudo tee -a /etc/nix/nix.custom.conf
   sudo launchctl kickstart -k system/systems.determinate.nix-daemon
   ```
   activation이 같은 내용을 선언적으로 다시 깔아주므로 이후에는 신경 쓸 필요 없다.
5. **첫 `switch`.** 이때는 `darwin-rebuild` 가 아직 PATH 에 없다 — 그 명령 자체가
   nix-darwin 이 깔아주는 것이고, 설치 프로그램은 따로 없다. 시스템을 한 번 빌드하면
   결과물 안에 들어 있으므로 그걸로 자기 자신을 설치한다. 레포 루트에서:
   ```sh
   nix build .#darwinConfigurations.$(scutil --get LocalHostName).system

   # 여기서 nix.custom.conf 를 비켜둔다. 이 자리는 activation 이 선언된 내용으로
   # 다시 채우는데, nix-darwin 은 내용을 알아보지 못하는 /etc 파일을 덮어쓰지
   # 않고 중단한다 — 4번을 했다면 확실히 그렇게 된다. 지우는 게 아니라 이름만
   # 바꾸는 것이고, 빌드는 위에서 이미 끝났으므로 캐시 설정도 제 몫을 다했다.
   sudo mv /etc/nix/nix.custom.conf{,.before-nix-darwin}

   sudo ./result/sw/bin/darwin-rebuild switch --flake .
   ```
   업스트림이 안내하는 `sudo nix run nix-darwin/master#darwin-rebuild -- switch` 도
   되지만 그건 nix-darwin 을 **master 에서** 끌어온다. 위 방식은 `flake.lock` 에
   핀 고정된 리비전을 쓰므로 두 번째 switch 부터와 같은 버전이다.
6. **App Management 권한 승인.** `home.stateVersion >= 25.11`이라
   `targets.darwin.copyApps`가 켜져 있고 Firefox.app을
   `~/Applications/Home Manager Apps/`로 복사한다. 거부하면 activation이 실패한다.
   시스템 설정 → 개인정보 보호 및 보안 → 앱 관리.
7. **GPG 키 가져오기.** 커밋 서명과 SSH 인증이 둘 다 이 키를 쓰므로 없으면 둘 다
   먹통이다. activation 이 없다는 걸 알아채고 절차를 그 자리에서 안내한다 —
   [운영 · GPG 키 가져오기](docs/operations.md#gpg-키-가져오기) 와 같은 내용이다.
8. **App Store 로그인** — 랩탑만. KakaoTalk과 WireGuard를 받을 Apple 계정으로
   App Store에 로그인하고 두 앱을 계정에 등록한다. 이후 switch가 설치·업데이트한다
   ([0016](docs/decisions/0016-mas-only-apps-installed-by-hand.md)). 로그인·권한 문제는
   switch 실패로 표시한다. 서버 맥은 WireGuard 앱 대신 터널 데몬을 쓴다 —
   [0029](docs/decisions/0029-wireguard-as-a-daemon-on-the-server-mac.md), 대신
   `/etc/wireguard/<iface>.conf` 를 놓는다
   ([운영](docs/operations.md#wireguard-서버-맥)).
9. **WARP service token** — 서버 역할의 맥만.
   [운영 · WARP service token](docs/operations.md#warp-service-token).

### 서버

1. NixOS 설치 후 `nixos-generate-config --show-hardware-config`를 실행해
   `hosts/server/hardware-configuration.nix`를 **통째로 교체한다.** 지금 들어 있는
   건 맥에서 flake가 평가되도록 하기 위한 자리표시자이고 부팅되지 않는다.
2. `services.openssh.settings.PasswordAuthentication = false`이므로 설치 시
   `users.users.bhyoo.openssh.authorizedKeys.keys`를 넣어두거나 콘솔로 접근한다.
3. `sudo nixos-rebuild switch --flake <path>#server`

### 하네스만 받는 리눅스 데스크톱

`bhyoo-desktop`은 OS, 셸, 앱을 배포판이 관리하고 이 레포에서는 에이전트 지침, 스킬,
MCP, 플러그인, 에이전트 설정만 받는다 (`home/roles/linux-harness.nix`,
[0034](docs/decisions/0034-harness-only-linux-desktop.md)). `omp`, `claude`, `codex`,
`agy`, `camofox-browser`, `herdr-core`, Node.js 22.19~24는 배포판 패키지로 먼저 설치한다.

1. **Nix 데몬.** `sudo systemctl enable --now nix-daemon.socket`
2. **Hindsight token을 KWallet에 저장.** 첫 switch가 `~/.omp/agent/.env`를 덮어쓰므로
   거기에만 있는 token은 먼저 옮긴다. 나머지 자격증명도 같은 형식으로 넣는다
   ([운영](docs/operations.md#리눅스-데스크톱의-자격증명)).

   ```sh
   secret-tool store --label='Hindsight API' service hindsight-api.bhyoo.com account "$USER"
   ```

3. **Codex 시스템 설정 연결.** Codex는 `/etc/codex`만 시스템 설정으로 읽는다. 한 번
   연결하면 이후 switch에는 root가 필요 없다.

   ```sh
   sudo install -d /etc/codex
   sudo ln -s ~/.config/codex-system/config.toml /etc/codex/config.toml
   ```

4. **기존 파일 백업.** 지침, 규칙, 스킬, `~/.claude/settings.json`, `~/.omp/agent`의
   설정은 `hm-backup` 없이 교체된다. `~/.omp/plugins`는 백업한 뒤 비우고, 손으로 설치한
   `herdr-veil`과 `herdr-veil-watch.service`는 제거한다.
5. **첫 switch.** `-n`을 붙이면 적용하지 않고 바뀔 내용만 보여준다.

   ```sh
   nix --extra-experimental-features 'nix-command flakes' run \
     'git+https://github.com/nix-community/home-manager.git?ref=master&shallow=1' -- \
     switch -b hm-backup \
     --flake 'git+https://github.com/isac322/nix-config.git?ref=main&shallow=1#bhyoo@bhyoo-desktop'
   ```

이후 레포의 최신 상태는 필요할 때 직접 가져온다. clone은 필요 없다.

```sh
home-manager switch --refresh -b hm-backup \
  --flake 'git+https://github.com/isac322/nix-config.git?ref=main&shallow=1#bhyoo@bhyoo-desktop'
```

## 업데이트

전체 갱신은 릴리스 스냅샷과 flake 입력을 함께 갱신한 뒤 각 기기에서 적용한다.

```sh
nix run .#update-packages
sudo darwin-rebuild switch --flake .#<hostname>  # macOS
# NixOS는 해당 기기에서 nixos-rebuild switch
```

lock과 스냅샷은 공유 상태다 — 한 기기에서 갱신하고 나머지는 pull 후 switch한다
([운영 · 기기 간 독립성](docs/operations.md#기기-간-독립성)).
`nix flake update`만 실행하면 별도 릴리스 스냅샷과 하위 입력 override는 갱신되지 않는다.
switch는 선언된 Homebrew 앱과 App Store 앱도 갱신한다. 인증·권한·호환성 문제로
완료하지 못한 업데이트는 실패로 보고하며, 실행 중인 앱의 새 버전 전환에는
별도 재시작이 필요할 수 있다.

macOS의 `update-packages`는 소스 갱신을 마친 뒤 Determinate Nix 자체도 stable
채널로 갱신한다. 이 단계에는 관리자 권한이 필요하며 Nix 데몬이 재시작될 수 있다.
Homebrew와 App Store 앱은 뒤이은 switch에서 갱신한다.

## 문서

- **[docs/reference.md](docs/reference.md)** — 무엇이 어디에 있나. 디렉터리 구조,
  층별 배분, 설치되는 CLI·앱 목록, 단축키 표, `pkgs/`, 이 레포를 인풋으로 쓰기.
- **[docs/operations.md](docs/operations.md)** — 손으로 하는 절차. GPG 키 반입,
  WARP service token, 캐시 푸시, 기기 간 독립성.
- **[docs/decisions/](docs/decisions/)** — 왜 이렇게 됐나. 결정 하나에 파일 하나.
