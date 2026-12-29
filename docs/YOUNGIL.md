# 영일이 2D

## 모션 조사

| 구현 및 검토한 버전 | 입력과 전환 | 시간, 반복, 중단 |
|---|---|---|
| [Muse Pixel, Apache-2.0](https://github.com/meta/muse-gadget-sdk/blob/f855b69b68b3d0965074c5fa80b52eb48b61cfcd/esp32/avatar/muse_pixel.c#L1080-L1129) | 매번 pose에서 mode, mode_t, working, level을 읽는다. 발화 강도에 입과 팔이 반응한다. | [시선 목표와 깜빡임](https://github.com/meta/muse-gadget-sdk/blob/f855b69b68b3d0965074c5fa80b52eb48b61cfcd/esp32/avatar/muse_pixel.c#L361-L410)을 별도 시각에 갱신한다. dt 상한 200ms, 시선 추종 계수 1−exp(−14dt), 깜빡임 160ms. 모드가 바뀌어도 시선 상태가 남는다. |
| [M5Stack Avatar, MIT](https://github.com/meganetaaan/m5stack-avatar/blob/7a90083edd9bbdc1a52ea13afe4d5c3b7fc7bfa8/src/Avatar.cpp#L39-L98) | [setExpression](https://github.com/meganetaaan/m5stack-avatar/blob/7a90083edd9bbdc1a52ea13afe4d5c3b7fc7bfa8/src/Avatar.cpp#L200-L238)이 현재 값을 바꾼다. 시선·입·자동 깜빡임의 제어가 독립적이다. | 그리기와 표정 갱신 루프가 따로 돈다. 경과 밀리초로 다음 시선과 깜빡임을 판단한다. 같은 표정 대입에 재생 큐가 없다. |

듣기 → 생각 → 처리처럼 새 입력을 줄 때 두 구현의 그리기 코드는 현재 상태를 참조한다. 영일이는 같은 원리를 전신에 적용하고 같은 ID 재수신을 무시한다. 위치와 속도를 유지하고 공중에서는 착지까지 계속한다. 발화 신호는 받지 않으므로 talking 입 모양은 기존 키프레임을 따른다. 공개 코드의 동작 원리만 참고했다.

## 그림과 좌표

채팅에서 제공한 GPT 원화 1판을 그대로 번들한다. 별도 모델 버전은 기록되지 않았다.
`app/macos/Resources/Youngil/Parts.png`(1254²)는 머리·모자·귀·몸통·발·손·꼬리·하트·웃는 입,
`Typing.png`(240²)는 키보드와 손가락 원본이다. YoungilArt가 처음 한 번만 색 마스크를 분리한다.
파란 천만 화자 색을 입히고 검은 선과 갈색 앞머리는 유지한다. 관절과 표정은 런타임에 합성한다.
좌표 원점은 LCD 왼쪽 위. 두 발 중심 (103,207), (137,207), 몸통 중심 (120,166),
머리 중심 (120,86), 꼬리 뿌리 (137,182), 키보드 상단 y=179. 원화와 출력은 1:1 픽셀 좌표가 다르다.

## 화면과 연결

- 새 설치는 영일이, 과거 실행 파일·설정·3D 선택 흔적이 있으면 클래식으로 시작한다. 이후에는 저장한 선택을 사용한다. 보드에서는 3D가 우선한다.
- 메뉴바는 3D 설정과 독립적으로 2D 캐릭터 선택을 따른다. 영일이는 48×48 기준 44×34 크기의 머리만 그린다. 표정을 고르기 전에는 초록색 눈과 미소를 보여 주고, 표정을 고르면 기존 FaceAnimator를 따른다. 모자 색은 직접 고르면 파랑, 앱이 고르면 해당 앱 색이다. 타이머는 얼굴 타원 위에 표시한다. 흑백에서는 타이머가 없을 때 테두리 무늬로 앱을 구분한다.
- Mac의 2D 렌더러는 현재 시각으로 관절을 갱신한다. 기본 15Hz, 빠른 동작은 30Hz를 목표로 한다. 240×240 RGB565 및 기존 적응형 JPEG 전송을 사용한다. 대기 중인 프레임은 항상 최신 한 장이다.
- 영일이 세션은 일반 영상과 분리하고 사용자가 시작하는 스트림에 양보한다. 화면 전환이나 업데이트 대기 시 해제한다. 전송 중에는 응답마다 최신 감정과 화자, 순번을 받아 이미 지난 동작을 다시 재생하지 않는다. 패널 단독 사용 시 기존 /view 갱신 주기를 따른다.
- 펌웨어는 스트리밍 중 대기 시간을 멈춘다. 자동 사진은 Mac에서 시계를 합성하고, 타이머와 알람, 절전용 수면, 시계와 모닥불은 보드에 넘긴다. 스트리밍 미지원 보드와 Mac 연결 전 화면은 기존 펌웨어 동작을 유지한다.
- 기본 애니메이션은 내장 파츠만 사용한다. 실행 시 모델 호출이나 원화 다운로드가 없다.

## 모션 구조

세 층으로 합성한다(`YoungilMotion.swift`, `YoungilBehavior.swift`).

- 자율층: 호흡과 흔들림 tempo는 seed 고정 noise로 조금씩 흔들려 정확한 반복이 없다. 깜빡임은 2.2–5.2초 랜덤 간격, 20% 확률로 두 번. 시선은 1.2–3.6초마다 랜덤 목표(35%는 정면)로 옮기고 머리가 0.14초 늦게 따라온다. 몸통 lean, 몸이 뜨고 내릴 때 귀와 꼬리가 늦게 반응한다.
- mood층: 78개 mood는 `moods.py`의 11개 그룹 posture(자세·호흡·시선 범위·fidget 표·간격) 위에 mood별 얼굴과 pose를 얹는다. 그룹 표는 `test_groups`가 `moods.py`와 대조한다.
- 행동층: 20개 move(hop, wave, nod, … peek)는 준비(dip) → 동작(overshoot) → 멈춤 → 정리 envelope를 가지고 mood pose에서 시작해 mood pose로 끝난다. mood 진입 시 그룹 대표 move를 1회(mood keyframe에 자체 진입 동작이 있으면 생략), 이후 그룹 간격마다 가중치로 fidget을 고르고 직전 move는 다시 고르지 않는다. 손을 쓰는 mood(타이핑·읽기·말하기 등)는 손과 몸을 건드리지 않는 move만, 잠·기절은 귀와 꼬리만 움직인다.

미리보기: `tools/youngil_gif/run.sh <출력 폴더> [비교 revision] [fps]`가 이전 revision과 작업 트리를 나란히 놓은 `youngil-compare.gif`와 move 시트 `youngil-moves.gif`를 만든다(ffmpeg 필요, gifsicle 있으면 압축).

## 검증

`test-youngil`은 임시 HOME에서 실제 Swift 렌더러로 78종, 6,006쌍, 동일 ID, 추가 중단, 한 시간의 가상 시계와 240px 경계를 검사한다. mood별 3분 검사로 calm·processing·sad·sleeping이 멈추지 않고 fidget이 여러 종류이며 연속 반복이 없는지, 깜빡임에 두 번 깜빡임이 섞이는지 확인한다. 메뉴바는 24pt @2x에서 머리 크기, 모자 색, 깜빡임, 타이머, 흑백 및 78개 대표 표정을 검사한다. `youngil-preview`는 임시 폴더에 검사용 프레임과 메뉴바의 기본 이미지(`menu-default.png`), 상태 비교표(`menu-states.png`), 표정 모음(`menu-expressions.png`)을 남긴다. `youngil-live`는 선택 실행하는 USB 검사다. 설치 앱이 연결한 빈 얼굴 화면에서만 12초간 테스트 렌더러의 최신 JPEG를 전송하고 세션을 반환한다. ACK 간격에는 유휴 15Hz 구간도 포함된다. 보드 통계는 광학 지연이나 실제 사용자 거리에서의 구분성을 측정하지 않는다.
