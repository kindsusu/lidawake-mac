# 깨어있기 (LidAwake)

맥북 덮개를 닫아도 잠들지 않고 계속 실행되게 하는 메뉴 막대 앱입니다. 설치 프로그램 없이 Swift 한 파일로 만듭니다.

## 기능

- 켜기 (끌 때까지) / 1·2·4·8시간 켜기 / 끄기
- 덮개 닫아도 계속 실행 (`pmset disablesleep`)
- 화면도 켜 두기 (선택)
- 배터리 20% 미만이면 자동으로 끄기
- 자동으로 꺼질 때 덮개가 닫혀 있고 외부 모니터가 없으면 바로 잠자기
- 앱 종료·재실행 시 잠자기 설정을 원래대로 되돌림
- 로그인 시 자동 실행
- 위치: 메뉴 막대 오른쪽(기본) 또는 노치 왼쪽
  - 노치 왼쪽은 [usage-widgets-mac](https://github.com/kindsusu/usage-widgets-mac) 위젯이 있으면 그 왼쪽에 붙습니다
  - 노치 왼쪽 아이콘을 ⌘ 누른 채 노치 쪽으로 끌어 놓으면 오른쪽으로 돌아갑니다

## 설치

Command Line Tools(`xcode-select --install`)만 있으면 됩니다.

```bash
./build.sh
```

`~/Desktop/깨어있기.app`이 만들어집니다. 처음 실행하면 관리자 권한 등록 창이 뜹니다.

## 관리자 권한

덮개를 닫아도 계속 실행하려면 `pmset disablesleep`을 바꿔야 하고, 이 명령은 관리자 권한이 필요합니다.
처음 한 번 비밀번호를 입력하면 `/etc/sudoers.d/lidawake`에 아래 두 명령만 비밀번호 없이 실행하도록 등록합니다.

```
<사용자> ALL=(root) NOPASSWD: /usr/bin/pmset -a disablesleep 0, /usr/bin/pmset -a disablesleep 1
```

메뉴의 **관리자 권한 해제…**로 지울 수 있습니다.

## 주의

덮개를 닫은 채 가방에 넣으면 열이 나고 배터리가 닳습니다. 다 쓰면 끄세요.
