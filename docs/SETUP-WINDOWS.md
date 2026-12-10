# Windows 手动安装 Android SDK（无 Android Studio）

本机实测环境：Windows 10 22H2、无管理员权限、`dl.google.com` 与 `maven.google.com` 均不可达。
结论：**绕开 sdkmanager，直接按仓库索引手动拉组件 zip**，比装 Android Studio 干净得多。

## 0. 前置：JDK 版本必须 17~21

AGP 8.7 / Gradle 8.9 **不支持 JDK 22+**（本机原装的 JDK 27 会直接报
`Unsupported class file major version 71`）。JDK 27 可保留，另装一个免安装 JDK 17 专供构建。

```
# 清华镜像，免安装 zip，解压即用
https://mirrors.tuna.tsinghua.edu.cn/Adoptium/17/jdk/x64/windows/OpenJDK17U-jdk_x64_windows_hotspot_17.0.21.1_2.zip
→ 解压到 F:\Java\jdk-17.0.21.1+2
```

## 1. 目录布局（F:\Android\Sdk）

```
F:\Android\Sdk\
├── cmdline-tools\latest\      # 可选，本方案不依赖
├── platform-tools\            # adb.exe …
├── platforms\android-35\      # android.jar, data\, source.properties
├── build-tools\35.0.0\        # aapt2.exe, d8.bat, apksigner.bat …
└── licenses\android-sdk-license
```

## 2. 组件下载地址（腾讯镜像代理了 Google 仓库）

索引：`https://mirrors.cloud.tencent.com/AndroidSDK/repository2-3.xml`（解析 `<remotePackage path=...>` 可取任意版本）

| 组件 | 文件 | 落地目录 |
|---|---|---|
| platforms;android-35 | `platform-35_r02.zip` | `platforms\android-35\`（zip 顶层即 `android-35/`，直接解压） |
| build-tools;35.0.0 | `build-tools_r35_windows.zip` | `build-tools\35.0.0\`（zip 顶层是 `android-15/`，**需改名**） |
| platform-tools | `platform-tools_r37.0.4-win.zip` | `Sdk\`（zip 顶层即 `platform-tools/`） |

下载前缀统一为 `https://mirrors.cloud.tencent.com/AndroidSDK/`。

解压用 Windows 自带 bsdtar（比 PowerShell/Python 快一个数量级）：

```bash
TAR=/c/Windows/System32/tar.exe
"$TAR" -xf platform-tools_r37.0.4-win.zip -C "F:/Android/Sdk"
"$TAR" -xf platform-35_r02.zip         -C "F:/Android/Sdk/platforms"
"$TAR" -xf build-tools_r35_windows.zip -C "F:/Android/Sdk/build-tools"
mv "F:/Android/Sdk/build-tools/android-15" "F:/Android/Sdk/build-tools/35.0.0"
```

## 3. licenses 文件（必须，否则 AGP 报未接受协议）

`F:\Android\Sdk\licenses\android-sdk-license`（无扩展名），每行一个 sha1：

```
24333f8a63b6825ea9c5514f83c2829b004d1fee
d56f5187479451eabf01fb78af6dfcb131a6481e
8933bad161af4178b1185d1a37fbf41ea5269c55
```

## 4. Gradle 8.9

```
https://services.gradle.org/distributions/gradle-8.9-bin.zip   # 会重定向到 GitHub release，国内可达
→ 解压到 F:\Gradle\gradle-8.9
```

## 5. 接进工程

`app/local.properties`（不要提交到版本库）：

```properties
sdk.dir=F:/Android/Sdk
```

构建时若系统 JAVA_HOME 指向 27，用环境变量覆盖：

```bash
export DOH_JAVA_HOME="F:/Java/jdk-17.0.21.1+2"
export GRADLE_BIN="F:/Gradle/gradle-8.9/bin/gradle"
bash tools/build.sh arm64
```

`tools/build.sh` 已内置探测：`$DOH_JAVA_HOME` → `$JAVA_HOME`(17~21) → `F:/Java/jdk-17*` → Adoptium/Java/jdk-17*；
Gradle 探测：`$GRADLE_BIN` → `app/gradlew` → PATH → `F:/Gradle/gradle-*/bin/gradle`。
并把 `GRADLE_USER_HOME` 改到工程内 `.gradle-home`（避免写 C 盘用户目录被限制）。

## 6. 必需：Maven 镜像

`maven.google.com` 在部分网络下返回空（curl exit 56）。`app/settings.gradle.kts` 已把阿里云镜像放最前：

```
https://maven.aliyun.com/repository/gradle-plugin
https://maven.aliyun.com/repository/google
https://maven.aliyun.com/repository/public
```

## 8. 实测踩到的坑（都已修好）

| 现象 | 根因 | 处理 |
|---|---|---|
| `Unsupported class file major version 71` | 系统装的是 JDK 27，AGP 8.7 只支持 17~21 | 另装 JDK 17，用 `DOH_JAVA_HOME` 指定 |
| `Failed to find Build Tools revision 34.0.0`，随后卡 9 分钟超时 | AGP 8.7 默认 buildToolsVersion 是 **34.0.0**，本地只有 35.0.0，于是去 `dl.google.com` 自动下载 | `app/build.gradle.kts` 显式 `buildToolsVersion = "35.0.0"`；`gradle.properties` 加 `android.builder.sdkDownload=false` |
| 依赖解析全挂（`maven.google.com` 返回空） | 该域名在部分网络不可达 | `settings.gradle.kts` 阿里云镜像放最前 |
| `curl (35) schannel: failed to receive handshake` 下载 dnsproxy | `objects.githubusercontent.com` TLS 被阻断 | `tools/fetch-dnsproxy.sh` 自动降级到 `ghproxy.net` 等加速源（可用 `GH_PROXY=` 指定） |
| `curl (23) Failure writing output` + `SAFE_DELETE_INVALID_PATH` | `mktemp -d` 落在不可写的 /tmp；脚本里的 `rm -rf $TMP` 被安全策略拦 | 临时目录改到工程内 `.tmp-dnsproxy`，只删单文件 |
| `rm -rf` 大目录被拦（批量删除阈值） | 安全策略 | 改为覆盖解压（`tar -x` 可直接覆盖），需要改名时用 `mv` 而非删了重建 |
| `xargs: environment is too large for exec` | MSYS 环境变量过大，gradle 脚本里的 xargs 告警 | 无害，构建照常进行 |

## 9. 自检

```bash
"F:/Java/jdk-17.0.21.1+2/bin/java" -version          # 17.x
ls F:/Android/Sdk/platforms/android-35/android.jar    # ~27MB
ls F:/Android/Sdk/build-tools/35.0.0/aapt2.exe
cat F:/Android/Sdk/platforms/android-35/source.properties | grep ApiLevel   # 35
```
