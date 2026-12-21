<p align="center"><img src="docs/icon.png" width="128" alt="깨어있기 아이콘"></p>

# 깨어있기 (LidAwake)

**맥북 덮개를 닫아도 잠들지 않게 해 주는 메뉴 막대 앱.**
긴 다운로드, AI 코딩 도구 작업, 빌드를 걸어 두고 덮개를 닫은 채 들고 다닐 때 씁니다.
배터리가 부족하거나 맥이 뜨거워지면 알아서 꺼지고 맥을 잠재우며, 그 전에 소리와 휴대폰 알림으로 알려 줍니다.

> English summary: a tiny macOS menu bar app that keeps a MacBook awake with the lid closed
> (`pmset disablesleep`), with timers, battery/heat cut-offs, auto-on while chosen apps or downloads run,
> and alerts by sound and [ntfy](https://ntfy.sh) push. UI is in Korean. Build with `./build.sh`.

## 주요 기능

| 기능 | 설명 |
|---|---|
| 켜기 / 시간 정해 켜기 | 끌 때까지, 또는 1·2·4·8시간. 정한 시간이 끝나면 자동으로 꺼짐 |
| 덮개 닫아도 계속 실행 | `pmset disablesleep`을 켜고 끔. **충전기 연결 중에만** 유지하도록 고를 수도 있음 |
| 화면도 켜 두기 | 화면 꺼짐까지 막을지 선택 |
| 배터리 보호 | 배터리 20% 미만이면 자동으로 끔 |
| 발열 보호 | macOS가 "뜨거움"으로 판단하면 자동으로 끔 |
| 안전하게 끄기 | 자동으로 꺼질 때 덮개가 닫혀 있고 외부 모니터가 없으면 맥을 바로 잠재움 |
| 미리 알림 | 배터리 25%, 맥이 따뜻해지기 시작할 때, 실제로 꺼졌을 때 → 맥 경고음·한국어 음성 + 휴대폰 푸시(ntfy) |
| 자동 켜기 | Claude, Codex, Gemini, 다운로드 진행 중일 때 자동으로 켜고 모두 끝나면 끔. 응용 프로그램 폴더에서 앱 추가 가능 |
| 남은 시간 표시 | 시간을 정해 켜면 메뉴 막대 아이콘 옆에 `1:23` |
| 위치 | 메뉴 막대 오른쪽(기본) 또는 노치 왼쪽 |
| 로그인 시 자동 실행 | 메뉴에서 켜고 끔 |

꺼져 있을 때는 달(🌙) 아이콘, 켜져 있을 때는 해(☀️) 아이콘이 메뉴 막대에 보입니다. 아이콘을 누르면 모든 설정이 나옵니다.

## 설치

macOS 13(Ventura) 이상, Apple Silicon·Intel 맥.

### 방법 1. 내려받기

1. [Releases](../../releases/latest)에서 `LidAwake-<버전>.zip`을 받아 풉니다.
2. `깨어있기.app`을 응용 프로그램 폴더(또는 원하는 곳)로 옮깁니다.
3. 처음 열 때 "확인되지 않은 개발자" 경고가 나옵니다. 이 앱은 Apple 개발자 서명이 없기 때문입니다.
   앱을 **우클릭 → 열기**, 또는 **시스템 설정 → 개인정보 보호 및 보안**에서 **그래도 열기**를 누르세요.

내려받은 파일이 맞는지 확인하려면 같은 릴리스의 `.sha256` 값과 비교하세요.

```bash
shasum -a 256 LidAwake-1.0.0.zip
```

### 방법 2. 직접 빌드

Command Line Tools만 있으면 됩니다(`xcode-select --install`). Xcode는 필요 없습니다.

```bash
git clone https://github.com/kindsusu/lidawake-mac.git
cd lidawake-mac
./build.sh                                  # 바탕화면에 설치
INSTALL_DIR=/Applications ./build.sh        # 응용 프로그램 폴더에 설치
```

직접 빌드한 앱은 격리 표시가 붙지 않아 경고 없이 열립니다.

## 처음 실행할 때

1. **관리자 권한 등록**: "덮개 닫아도 계속 실행"에 필요합니다. 아래 [권한](#관리자-권한과-안전성)을 읽어 보고 **등록**을 누른 뒤 macOS 비밀번호 창에 비밀번호를 넣습니다. 등록하지 않아도 "가만히 두면 잠드는 것"은 막을 수 있지만, 덮개를 닫으면 잠듭니다.
2. **다운로드 폴더 접근**: 자동 켜기의 "다운로드 진행 중" 감지에 쓰입니다. 허용하지 않으면 그 감지만 빠집니다.
3. 메뉴 막대 아이콘 → **켜기**.

## 휴대폰 알림 (ntfy)

덮개를 닫으면 맥 화면 알림은 볼 수 없어서, 휴대폰 푸시를 함께 씁니다. 안드로이드·iOS 모두 됩니다.

1. 휴대폰에 [ntfy](https://ntfy.sh) 앱을 설치합니다(무료, 계정 불필요).
2. 맥 메뉴 → **알림 → 휴대폰 알림(ntfy) 설정…** → 무작위로 만들어진 주제 이름을 **저장하고 복사**.
3. ntfy 앱에서 **+** → 같은 주제 이름을 구독.
4. **알림 → 시험 알림 보내기**로 확인.

- 주제 이름을 아는 사람은 누구나 그 알림을 볼 수 있습니다. 무작위 이름을 그대로 쓰세요.
- 알림 문구("배터리 25%" 같은 것)는 ntfy.sh 공용 서버를 거쳐 전달됩니다.
- 주제 이름은 그 맥의 앱 설정(`~/Library/Preferences/local.lidawake.plist`)에만 저장됩니다.

## 자동 켜기

메뉴 → **자동 켜기**에서 대상을 고릅니다. 하나라도 실행 중이면 켜지고, 모두 끝나면 꺼집니다.

| 기본 대상 | 감지 방법 |
|---|---|
| Claude | Claude 데스크톱 앱, `claude` 명령 |
| Codex (ChatGPT) | ChatGPT 앱, `codex` 명령 |
| Gemini | 이름에 "gemini"가 들어간 앱, `gemini` 명령 |
| 다운로드 진행 중 | `~/Downloads`의 받는 중 파일(.crdownload·.download·.part 등) 중 최근 10분 안에 바뀐 것 |

- **앱 추가…**로 응용 프로그램 폴더에서 원하는 앱을 넣고, **목록에서 빼기**로 지웁니다.
- 손으로 끄면 대상이 모두 끝날 때까지 다시 켜지지 않습니다.
- Claude 데스크톱 앱처럼 늘 켜 두는 앱을 대상에 두면 사실상 항상 켜져 있게 됩니다. 이럴 때는 **충전기 연결 중에만**을 함께 켜 두기를 권합니다.

## 위치

메뉴 → **위치**에서 **오른쪽** 또는 **노치 왼쪽**을 고릅니다.

- 노치 왼쪽: 메뉴 막대 아이콘이 많아 노치 뒤로 숨을 때 쓰세요. [usage-widgets-mac](https://github.com/kindsusu/usage-widgets-mac) 위젯이 노치 왼쪽에 있으면 그 왼쪽에 겹치지 않게 붙습니다.
- 노치 왼쪽 아이콘을 ⌘ 누른 채 노치 쪽으로 끌어 놓으면 오른쪽으로 돌아갑니다.
- 오른쪽 아이콘은 macOS 방식대로 ⌘ 드래그로 순서를 바꿀 수 있습니다. 노치 왼쪽으로 옮기는 것은 메뉴로만 됩니다.

## 관리자 권한과 안전성

"덮개 닫아도 계속 실행"은 `pmset disablesleep 1`이 필요하고, 이 명령은 관리자 권한이 있어야 합니다.
처음 한 번 등록하면 `/etc/sudoers.d/lidawake`에 **아래 두 명령만** 비밀번호 없이 실행하도록 규칙이 생깁니다.

```
<사용자> ALL=(root) NOPASSWD: /usr/bin/pmset -a disablesleep 0, /usr/bin/pmset -a disablesleep 1
```

- 등록 전에 `visudo -cf`로 문법을 검사하고, 소유자 root·권한 0440으로 설치합니다.
- 다른 관리자 명령은 여전히 비밀번호가 필요합니다.
- 메뉴 → **관리자 권한 해제…**로 언제든 지울 수 있습니다.

앱이 잠자기 설정을 원래대로 되돌리는 경우는 다음과 같습니다.

- 끄기, 앱 종료, 로그아웃, `kill`(SIGTERM)
- 시간 만료, 배터리 20% 미만, 발열 자동 끄기
- 앱이 비정상 종료돼 `disablesleep`이 켜진 채 남았다면 다음 실행 때 원래대로

지금 상태는 아래 명령으로 확인할 수 있습니다. `SleepDisabled 1`이면 덮개를 닫아도 잠들지 않는 상태입니다.

```bash
pmset -g | grep -i sleepdisabled
```

> ⚠️ 덮개를 닫은 채 가방에 넣으면 열이 쌓이고 배터리가 닳습니다. 발열·배터리 보호를 켜 두고, 다 쓰면 끄세요.

## 지우기

1. 메뉴 → **관리자 권한 해제…** (sudoers 규칙 삭제, `disablesleep 0`)
2. 메뉴 → **로그인 시 자동 실행** 끄기
3. **종료** 후 `깨어있기.app` 삭제
4. 설정까지 지우려면:

```bash
defaults delete local.lidawake
```

## 알려진 한계

- Apple 개발자 서명이 없어서(ad-hoc 서명) 내려받은 앱은 처음 한 번 "그래도 열기"가 필요합니다.
- 화면에 뜨는 메뉴와 음성은 한국어입니다.
- 노치 왼쪽 아이콘은 앞에 있는 앱의 메뉴가 길면 그 끝을 가릴 수 있습니다.
- 발열 판단은 macOS가 알려 주는 단계(`ProcessInfo.thermalState`)를 따릅니다. 실제 온도 값을 읽지는 않습니다.
- Intel 맥용 빌드는 만들어지지만, Intel 맥에서 실행해 보지는 않았습니다.

## 구조

| 파일 | 내용 |
|---|---|
| `Sources/main.swift` | 앱 전체 (AppKit, IOKit, ServiceManagement) |
| `Info.plist` | 번들 정보 (`local.lidawake`, 메뉴 막대 전용 `LSUIElement`) |
| `build.sh` | universal 빌드·ad-hoc 서명·설치·배포 zip |
| `make_icon.swift` | 앱 아이콘(`AppIcon.icns`) 생성 |

## 라이선스

[MIT](LICENSE)
