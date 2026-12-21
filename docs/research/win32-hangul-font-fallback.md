# Windows 기본 설정에서 한글 글리프 fallback

- Ticket: https://github.com/yeongkyo1997/ghostty/issues/15
- 재현 기준: `win32-port` (`08af910d6`) + `task/win32-build-env` (`f6549a12f`)의 `src` 변경을 임시로 적용, `zig build test -Dapp-runtime=none -Dtest-filter="probe: windows hangul" -Dtest-shards=1`
- 환경: Zig 0.17.0 (`C:\Users\windm\tools\zig-x86_64-windows-0.17.0`), MSVC 14.52, Windows 11 Home build 26300, 시스템 로캘 `ko-KR`, `C:\Windows\Fonts` 에 564개 파일 (Korean Supplemental Fonts, MS Office의 HY 폰트, OEM LG 폰트, Noto Sans/Serif KR 포함)
- 범위: `font-family` 를 지정하지 않은 기본 설정에서 한글 코드포인트가 어느 폰트로 가는지, 그 폰트가 2셀 안에 들어가는지, 셀 메트릭과 어긋나지 않는지

## 질문

`freetype_windows` 디스커버리(`src/font/discovery.zig` 의 `Windows`)는 기본 설정에서 U+AC00 '가' 를 그릴 때 어느 폰트를 고르는가. 맑은 고딕(`malgun.ttf`)이 잡히지 않는다면 Windows용 기본 fallback을 apprt나 설정 쪽에서 정해야 하는가. 고른 폰트에서 한글이 2셀 폭으로 정렬되고 높이와 baseline이 내장 기본 폰트와 맞는가.

## 요약

- **이 PC에서는 맑은 고딕이 아니라 바탕(`batang.ttc`)이 잡힌다.** `Windows.discoverFallback` 은 정렬이나 점수 없이 `%SYSTEMROOT%\Fonts` 를 디렉터리 순서대로 훑고, cmap에 코드포인트가 있는 첫 파일을 돌려준다. NTFS는 대소문자 무시 알파벳 순으로 돌려주므로 `batang.ttc` 가 `gulim.ttc`, `H2*.TTF`, `malgun.ttf` 보다 먼저 나온다.
- 바탕은 Windows 10/11에서 한국어를 추가하면 함께 깔리는 Korean Supplemental Fonts(Feature on Demand)에 들어 있다. 즉 **한국어 Windows 사용자는 대부분 바탕을 받는다.** 한국어 FOD가 없는 Windows에서는 기본 설치 폰트 중 한글이 있는 파일이 `malgun*.ttf` 뿐이라 맑은 고딕이 잡힌다. 결과가 설치된 폰트의 파일 이름에 따라 바뀐다 (Office의 `H2*`, OEM의 `LG*` 도 `malgun.ttf` 보다 앞선다).
- 바탕은 11-25 ppem에 흑백 임베디드 비트맵이 있다. Ghostty의 FreeType 로드 플래그에는 `no_bitmap` 이 없어서, Windows 기본 `font-size` 인 12pt, 96 DPI(배율 100%)에서는 한글이 18 ppem이 되어 **안티앨리어싱 없는 흑백 비트맵 명조**로 그려진다 (실측: `FT_GLYPH_FORMAT_BITMAP`, `pixel_mode=1`). 144 DPI(27 ppem)부터는 아웃라인이다.
- 폭과 높이는 바탕과 맑은 고딕 모두 문제없다. 셀 크기는 primary(내장 JetBrains Mono)로만 정해지고, fallback은 `ic_width` 기준으로 18 ppem(96 DPI 12pt)으로 맞춰진다. 한글 글리프는 2셀(20 px) 안에 15-18 px, 셀 높이(21 px) 안에 3-20 px로 들어간다. 잘리거나 다음 셀로 넘치지 않는다. 한글 바닥은 라틴 baseline보다 2-3 px 낮은데, CJK 글리프의 일반적인 위치다.
- **권장: Windows 디스커버리 백엔드의 `discoverFallback` 에서, 코드포인트가 한글 블록이면 디렉터리를 훑기 전에 `%SYSTEMROOT%\Fonts\malgun.ttf` 를 먼저 시도한다.** 파일이 없거나 코드포인트가 없으면 지금처럼 디렉터리를 훑는다. apprt와 설정 기본값은 건드리지 않는다. `Windows` 구조체는 `freetype_windows` 백엔드에서만 컴파일되므로 다른 플랫폼에 영향이 없다.
- 기각: 설정 기본값 `font-codepoint-map` (사용자 `font-family` 보다 우선해서 D2Coding 같은 사용자 한글 폰트를 덮는다), 기본 `font-family` 에 맑은 고딕 추가 (primary가 되어 라틴과 셀 크기가 바뀐다), apprt에서 처리 (apprt는 폰트 디스커버리에 관여하지 않는다), 그대로 두기 (한국어 Windows에서 흑백 비트맵 명조).
- 지금 당장 쓸 수 있는 사용자 우회: `font-codepoint-map = U+1100-U+11FF,U+3130-U+318F,U+A960-U+A97F,U+AC00-U+D7A3,U+D7B0-U+D7FF=Malgun Gothic` (실측으로 맑은 고딕 선택과 메트릭 확인).

## 1. 코드 경로

### 1.1 기본 설정의 폰트 구성

- Windows 타깃의 폰트 백엔드는 `.freetype_windows` 다 (`src/font/backend.zig:49-55`). fontconfig를 피하고 FreeType으로 폰트 디렉터리를 훑는다.
- `font-family` 가 비어 있으면 `SharedGridSet` 은 디스커버리로 찾을 primary가 없다. `completeStyles` 뒤에 내장 JetBrains Mono(가변)를 regular/bold/italic/bold_italic으로, 그다음 Symbols Nerd Font를 넣는다 (`src/font/SharedGridSet.zig:258-334`). 그래서 index 0(primary)은 내장 JetBrains Mono이고 셀 메트릭은 이것으로 정해진다 (`Collection.updateMetrics`, `src/font/Collection.zig:674`).
- JetBrains Mono에는 한글이 없으므로 '가' 는 `CodepointResolver.getIndex` 의 6단계, 디스커버리 fallback으로 간다 (`src/font/CodepointResolver.zig:169-218`). 이때 설명자는 `.codepoint = cp`, `.monospace = false` 이고 family는 없다. 굵은 글꼴 요청도 먼저 regular로 내려온다 (`:162-167`).

### 1.2 `Windows.discoverFallback` 이 고르는 방식

- `discoverFallback` 은 `collection` 을 버리고 `discover` 를 그대로 부른다 (`src/font/discovery.zig:1029-1037`).
- 반복자는 `%SYSTEMROOT%\Fonts` 다음 `%LOCALAPPDATA%\Microsoft\Windows\Fonts` 를 `std.Io.Dir.iterate` 로 훑는다. 확장자가 `.ttf`/`.ttc`/`.otf` 인 파일만 FreeType으로 열고 (`:1227-1231`), TTC는 face index 0-15를 본다 (`:1169`). `matches` 는 family가 없으면 cmap에 코드포인트가 있는지만 본다 (`:1192-1200`). 처음 맞는 face를 돌려준다.
- 정렬, 점수, monospace/스타일 비교가 없다. macOS의 `CoreText.discoverFallback` 이 CJK 통합 한자에 대해 `CTFontCreateForString` 으로 시스템 로캘을 반영하는 것(`src/font/discovery.zig:483-542`)과 다르다.
- Zig 0.17의 디렉터리 반복은 Windows에서 `NtQueryDirectoryFile` 을 쓴다 (`lib/std/Io/Threaded.zig:6104`). Microsoft는 순서를 보장하지 않는다고 적는다. [FindNextFileW](https://learn.microsoft.com/en-us/windows/win32/api/fileapi/nf-fileapi-findnextfilew): "The order in which the search returns the files, such as alphabetical order, is not guaranteed, and is dependent on the file system." 이 PC(NTFS)의 실측 순서는 대소문자 무시 알파벳 순이었다.

### 1.3 fallback 크기 조정

- 디스커버리로 찾은 fallback은 `size_adjustment = font.default_fallback_adjustment` 로 추가된다 (`src/font/CodepointResolver.zig:207-211`). 그 값은 `.ic_width` 다 (`src/font/main.zig:73`).
- `Collection.scaleFactor` 는 primary와 fallback의 '水'(U+6C34) advance를 em 단위로 맞춘다. fallback에 '水' 가 없으면 ex height, cap height, line height 순으로 내려간다 (`src/font/Collection.zig:593-660`).
- JetBrains Mono에는 '水' 가 없어서 `icWidth()` 추정값 `min(asciiHeight, 2 * cell_width)` 을 쓴다 (`src/font/Metrics.zig:182-185`). 바탕과 맑은 고딕은 모두 '水' 가 있다 (실측 `ic_width` = 1 em).
- 셀 크기는 primary로만 정해지므로 fallback이 줄 높이를 바꾸지 않는다. 한글 셀이 2칸인 것은 터미널의 문자 폭(East Asian Wide)으로 정해지고, 렌더러는 `cell_width = cell.gridWidth()` 와 `constraint = .none` 으로 그린다 (`src/renderer/generic.zig:3492-3512`).

### 1.4 임베디드 비트맵

- `Face.glyphLoadFlags` 는 `no_bitmap` 을 켜지 않는다 (`src/font/face/freetype.zig:356-390`). [FreeType FT_LOAD_DEFAULT](https://freetype.org/freetype2/docs/reference/ft2-glyph_retrieval.html): "FreeType looks for a bitmap for the glyph corresponding to the face's current size. If one is found, the function returns." 그래서 현재 ppem에 비트맵 strike가 있으면 그것을 쓴다.

## 2. Windows가 기본으로 주는 한글 폰트 (1차 출처)

- [Windows 10 font list](https://learn.microsoft.com/en-us/typography/fonts/windows_10_font_list), [Windows 11 font list](https://learn.microsoft.com/en-us/typography/fonts/windows_11_font_list): 기본 목록에 "Malgun Gothic | Malgun.ttf", "Malgun Gothic Bold | Malgunbd.ttf", "Malgun Gothic Semilight | Malgunsl.ttf" 가 있다. Batang, Dotum, Gulim, Gungsuh는 "Korean Supplemental Fonts" 절(Feature On Demand 패키지)에 있다 (Batang.ttc, Gulim.ttc).
- Windows 10 목록 서문: "a number of fonts have been moved into optional, on-demand packages. These packages are designed around the different scripts..."
- [Language FOD](https://learn.microsoft.com/en-us/windows-hardware/manufacture/desktop/features-on-demand-language-fod): "When adding languages for some regions, you'll need to add fonts." ko-KR의 필요 capability는 `Language.Fonts.Kore~~~und-KORE~0.0.1.0` 이다.
- 이 PC의 `HKLM\SOFTWARE\Microsoft\Windows NT\CurrentVersion\FontLink\SystemLink` 의 `Segoe UI` 값 (ko-KR): `TAHOMA.TTF,Tahoma`, `MALGUN.TTF,Malgun Gothic,128,96`, `MALGUN.TTF,Malgun Gothic`, `GULIM.TTC,Gulim`, `MEIRYO.TTC,Meiryo UI,...` 순이다. Windows UI 자체의 한글 fallback은 맑은 고딕이 먼저다. `Consolas` 값은 없다.
- [IDWriteFontFallback](https://learn.microsoft.com/en-us/windows/win32/api/dwrite_2/nn-dwrite_2-idwritefontfallback): 시스템 fallback은 `IDWriteFactory2::GetSystemFontFallback` 으로 얻고 `MapCharacters` 로 문자 범위에 맞는 폰트를 고른다. 최소 지원은 Windows 8.1이다.

## 3. 실측

프로브는 `src/font/discovery.zig` 와 `src/font/SharedGridSet.zig` 에 임시 테스트를 붙여 돌렸다 (커밋하지 않음). `zig build test` 를 Windows에서 돌리려면 `task/win32-build-env` 의 `src` 변경(`posix_c` 의 `pwd.h` 등)과 `src/terminal/mouse.zig` 의 `app_runtime` switch에 `.win32` 분기가 더 필요했다 (`-Dapp-runtime=none` 이어도 `refAllDeclsRecursive` 가 switch 전체를 검사한다).

### 3.1 디스커버리 순서 (`Windows.discoverFallback`, 설명자 `{ .codepoint, .size = 12 }`)

| 코드포인트 | 1번째 | 2번째 | 3번째 |
| --- | --- | --- | --- |
| U+AC00 '가' | `batang.ttc` (Batang) | `gulim.ttc` (Gulim) | `H2GPRM.TTF` (HYGraphic-Medium) |
| U+D7A3 '힣', U+3131 'ㄱ', U+1100 'ᄀ', U+3042 'あ' | 같음 | 같음 | 같음 |
| U+4E00 '一' | `batang.ttc` | `gulim.ttc` | `H2GTRE.TTF` |

- U+AC00 이 있는 파일은 모두 30개였다. 순서: `batang.ttc`, `gulim.ttc`, `H2*.TTF` 11개, `HM*.TT?` 6개, `LG PC.ttf`, `LG_Smart_UI-*.ttf` 4개, `malgun.ttf`, `malgunbd.ttf`, `malgunsl.ttf`, `NGULIM.TTF`, `NotoSansKR-VF.ttf`, `NotoSerifKR-VF.ttf`. 맑은 고딕은 25번째다.
- 기본 설치 목록의 다른 CJK 폰트(`msgothic.ttc`, `msyh.ttc`, `msjh.ttc`, `simsun.ttc`, `YuGoth*.ttc`)에는 U+AC00 이 없었다. 그래서 한국어 FOD도 Office도 없는 Windows에서는 맑은 고딕이 첫 번째가 된다.
- 비트맵 strike(`num_fixed_sizes`): `batang.ttc`, `gulim.ttc`, `NGULIM.TTF` 는 11-25 ppem의 15개. `malgun.ttf` 와 나머지는 0개.
- 비용 (디스크 캐시가 데워진 상태): 첫 한글 lookup 12-22 ms (바탕이 앞쪽이라 빠르다). 30개를 모두 열거하는 데 694 ms. 아무 폰트에도 없는 U+10FFFD 로 전체를 훑는 데 106 ms.

### 3.2 바탕의 글리프 형식 (FreeType 직접, `FT_LOAD_DEFAULT | FT_LOAD_NO_HINTING`, U+AC00)

| 파일 | ppem | 형식 | pixel_mode |
| --- | --- | --- | --- |
| `batang.ttc` | 18 | bitmap | 1 (MONO) |
| `batang.ttc` | 27 | outline | 2 (GRAY) |
| `malgun.ttf` | 18 | outline | 2 (GRAY) |
| `malgun.ttf` | 27 | outline | 2 (GRAY) |

### 3.3 셀 메트릭과 글리프 위치 (`SharedGridSet` 기본 설정, `renderGlyph` 에 `cell_width = 2`)

y는 셀 바닥에서 잰 px. 라틴 'A' 의 바닥이 baseline이다.

**기본(바탕)**

| 크기 | 셀 (w x h, baseline) | 'A' (x, y) | 한글 face, ppem | '가' x (가용) | '가' y | '힣' x | '힣' y |
| --- | --- | --- | --- | --- | --- | --- | --- |
| 12pt, 96 DPI | 10 x 21, 5 | 0-9, 5-17 | Batang, 18 | 0-18 (20) | 2-20 | 0-18 | 2-20 |
| 12pt, 144 DPI | 14 x 32, 7 | 1-14, 7-25 | Batang, 27 | 1-27 (28) | 3-29 | 2-24 | 4-29 |
| 13pt, 96 DPI | 10 x 22, 5 | 0-10, 5-18 | Batang, 19 | 0-18 (20) | 2-20 | 0-18 | 2-20 |

96 DPI에서 바탕 글리프가 모두 18x18로 같은 것은 비트맵 strike이기 때문이다 (3.2).

**`font-codepoint-map` 으로 맑은 고딕 지정**

| 크기 | 셀 | 한글 face, ppem | '가' x (가용) | '가' y | '힣' x | '힣' y | '국' x | '국' y |
| --- | --- | --- | --- | --- | --- | --- | --- | --- |
| 12pt, 96 DPI | 10 x 21, 5 | Malgun Gothic, 18 | 1-17 (20) | 3-20 | 1-16 | 3-21 | 1-17 | 3-19 |
| 12pt, 144 DPI | 14 x 32, 7 | Malgun Gothic, 27 | 2-26 (28) | 4-30 | 1-24 | 4-30 | 1-25 | 4-29 |

- 셀 크기는 두 경우가 같다. fallback이 셀 메트릭을 바꾸지 않는다.
- 모든 한글 글리프가 2셀 폭 안에 들어가고 왼쪽 여백 0-2 px로 거의 가운데다. 세로도 셀 안이다. 맑은 고딕 '힣' 은 96 DPI에서 위끝이 셀 위끝(21)에 닿는다.
- 한글 바닥은 라틴 baseline보다 2-3 px 낮고, 위끝은 라틴 대문자보다 3-5 px 높다. `ic_width` 조정으로 한글 em이 라틴 em의 1.09배(16 → 18 ppem)가 되기 때문이다. 업스트림 공통 동작이고 셀 밖으로 나가지 않으므로 고치지 않는다.
- `bold` 로 요청한 '가' 도 regular 맑은 고딕/바탕으로 간다 (1.1의 5단계). 굵은 한글이 굵게 나오지 않는 것은 모든 플랫폼 공통이다.

## 4. 어디서 정할 것인가

| 안 | 동작 | 평가 |
| --- | --- | --- |
| A. 그대로 둔다 | 디렉터리 순서 첫 파일 | 한국어 Windows에서 바탕. 96 DPI에서 약 8-17pt(기본 `font-size` 12pt 포함)일 때 흑백 비트맵 명조. 결과가 설치된 폰트 이름에 달려 있다. 기각 |
| B. 설정 기본값 `font-codepoint-map` (Windows만) | 한글 블록을 맑은 고딕으로 | codepoint override는 `getIndex` 2단계라 로드된 폰트보다 우선한다 (`src/font/CodepointResolver.zig:132-137`). 사용자가 `font-family = D2Coding` 을 줘도 한글은 맑은 고딕이 된다. 공용 `Config.zig` 에 플랫폼 분기가 생긴다. 기각 |
| C. 기본 `font-family` 에 맑은 고딕 | 맑은 고딕이 primary | 라틴까지 맑은 고딕(비례폭)이 되고 셀 크기가 바뀐다. 기각 |
| D. apprt에서 처리 | - | apprt는 폰트 디스커버리에 관여하지 않는다. 결국 B나 C를 apprt가 주입하는 형태가 된다. 기각 |
| **E. `Windows.discoverFallback` 에서 한글이면 `malgun.ttf` 먼저** | fallback 단계에서만, 사용자 폰트가 못 그릴 때만 | 사용자 `font-family`/`font-codepoint-map` 이 우선한다. 기본 설치 폰트라 FOD 유무와 무관하다. Windows 전용 백엔드 안의 변경이다. **권장** |
| F. `SystemLink` 레지스트리 순서를 선호 목록으로 | 로캘에 맞는 CJK 전체 | 한자·가나까지 로캘 순서를 따른다. REG_MULTI_SZ 파싱과 TTC face 이름 대조가 필요하다. MVP에는 과하다. 후속 |
| G. DirectWrite `IDWriteFontFallback::MapCharacters` | 시스템 fallback 그대로 | macOS CoreText 경로와 같은 성격이고 가장 정확하다. COM 바인딩과 파일 경로 역추적(`IDWriteLocalFontFileLoader`)이 필요하다. 후속 |

### 4.1 E의 모양

- 한글 블록 판정: U+1100-U+11FF, U+3130-U+318F, U+A960-U+A97F, U+AC00-U+D7AF, U+D7B0-U+D7FF, U+FFA0-U+FFDC.
- `DiscoverIterator.State` 앞에 `.preferred` 를 두고, `discoverFallback` 이 한글 코드포인트일 때만 이 상태로 시작한다. `next()` 는 `systemFontsPath()` 에 `malgun.ttf` 를 붙여 `tryMatch` 와 같은 검사(cmap)를 하고, 맞으면 돌려준다. 실패하거나 다음 호출이면 `.system` 으로 넘어가 지금처럼 훑는다. 디렉터리를 훑을 때 `malgun.ttf` 가 한 번 더 나올 수 있지만 resolver가 첫 결과를 받으면 끝나므로 문제없다.
- 굵은 글꼴용 `malgunbd.ttf` 는 쓰지 않는다. resolver가 fallback을 regular로만 찾기 때문이다 (1.1).
- 검증: 3.3의 `SharedGridSet` 프로브를 기본 설정으로 돌려 '가' 의 face가 `Malgun Gothic` 인지 본다. 사용자가 `font-codepoint-map` 을 주면 여전히 그쪽이 이기는지도 본다.

## 5. 남은 질문

- F/G(로캘 인식 CJK fallback)를 언제 할지. 한자·가나는 지금 바탕이 잡히고, E는 한글만 바꾼다.
- 바탕·굴림처럼 흑백 비트맵 strike가 있는 폰트를 사용자가 직접 고른 경우에도 `no_bitmap` 을 줄지. 코어 `freetype.zig` 공용 경로라 이 지도 범위 밖이다.
- Windows에서 `zig build test` 를 돌리려면 `mouse.zig` 등 `app_runtime` switch에 `.win32` 분기가 필요하다. CI job을 붙일 때 같이 처리해야 한다.
