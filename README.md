# Sleep Control

Mac의 잠자기를 메뉴바에서 켜고 끄는 앱입니다.

## 요구 사항

- Apple Silicon Mac (M1 이후)
- macOS 15 이상
- 관리자 계정 (처음 한 번 도우미 설치에 필요)

## 설치

1. [Releases](https://github.com/carrotheadBerto/sleep-control/releases/latest)에서 zip 파일을 받아 압축을 풉니다.
2. `Sleep Control.app`을 **응용 프로그램** 폴더로 옮기고 실행합니다.
3. Apple 공증을 받지 않은 앱이라 처음에는 차단됩니다. **시스템 설정 → 개인정보 보호 및 보안**에서 **그래도 열기**를 누르세요.
4. 처음 켤 때 관리자 암호를 입력합니다. 앱은 암호를 저장하지 않습니다.

## 사용

메뉴바 아이콘을 눌러 켜거나 끕니다.

| 아이콘 | 상태 |
|---|---|
| 달 | 잠자기 허용 |
| 빗금 친 달 | 잠자기 금지 |

- **켜기**: 자동 잠자기를 금지하고 화면도 꺼지지 않게 합니다.
- **끄기**: 화면 꺼짐 시간을 원래 값으로 되돌리고 잠자기를 허용합니다.
- **앱을 종료해도 설정은 유지됩니다.** 노트북을 가방에 넣기 전에는 반드시 끄세요.

## 삭제

1. 앱에서 **끄기**(또는 **복원**)를 누릅니다. 먼저 하지 않으면 원래 화면 꺼짐 시간을 앱에서 되돌릴 수 없습니다.
2. 앱을 종료하고 응용 프로그램 폴더에서 삭제합니다.
3. 도우미를 제거합니다.

```sh
sudo launchctl bootout system/local.sleepcontrol.helper
sudo rm -f /Library/LaunchDaemons/local.sleepcontrol.helper.plist /Library/PrivilegedHelperTools/local.sleepcontrol.helper /var/run/local.sleepcontrol.sock
```

## 직접 빌드

Xcode 명령줄 도구(`xcode-select --install`)가 필요합니다.

```sh
./work/build.sh
```

결과물은 `outputs/Sleep Control.app`입니다. 변경 내역은 [CHANGELOG.md](CHANGELOG.md)에 있습니다.
