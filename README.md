# AirDrop-WSL

在 Windows 上跟 iPhone／Mac 互傳 AirDrop——用一張便宜的 USB Wi-Fi 網卡（RTL8811AU／8821AU，例如 TP-Link Archer T2U Nano），透過 WSL2 跑 [owly](https://github.com/t4t5/owly) 的 AWDL／AirDrop。

AirDrop between Windows and iPhone/Mac, using a cheap USB Wi-Fi adapter (RTL8811AU/8821AU, e.g. TP-Link Archer T2U Nano) in WSL2 running [owly](https://github.com/t4t5/owly). [English below](#english).

> **實驗性質。** 目前只在一台電腦上驗證過：Windows 11（26200）、WSL 2.7.8（核心 6.18.33.1）、TP-Link Archer T2U Nano（`2357:011e`）、iPhone。其他網卡／核心版本歡迎回報。

## 功能

- **iPhone → 電腦**：檔案和資料夾自動存到「下載」資料夾裡的 `AirDrop`（「下載」搬到別的磁碟或 OneDrive 也找得到），右下角跳出提示，點一下在檔案總管顯示；傳網址會跳出提示，點一下用瀏覽器開啟。
- **電腦 → iPhone**：檔案總管右鍵「傳送到 → iPhone (AirDrop)」，或托盤選單「傳送檔案／連結到 iPhone」。滑鼠移到托盤圖示可看傳送進度。
- **托盤選單**：狀態、開啟資料夾、記錄、診斷資訊、變更裝置名稱、暫停接收（同時讓 WSL 釋放記憶體）、重新連接網卡、共享網卡、重新啟動後端、重新編譯驅動、壓縮 WSL 磁碟、開機自動啟動。
- **全自動**：登入後自動啟動；網卡換 USB 孔、重開機後 USB 編號改變、電腦睡眠喚醒後，都會自己重新接上。WSL 核心更新時，托盤會提示並可一鍵重新編譯驅動。

## 原理

```
iPhone ──AWDL (Wi-Fi)──> USB 網卡 ──usbipd──> WSL2: rtw88 驅動（已修補）
                                                  └─ owly：AWDL + AirDrop 收發
                                                  └─ systemd 服務：搬檔、狀態、假 BlueZ
iPhone <──BLE 喚醒廣播── Windows 藍牙 <── ble-adv.exe <── 托盤程式（AirDropTray.ps1）
```

- **收**：owly 在 WSL 裡用網卡跑 AWDL，接收端自動接受，檔案搬到 Windows 的下載資料夾。
- **傳**：iPhone 要先收到 BLE 廣播才會打開 AirDrop 接收。WSL 沒有藍牙，所以 WSL 裡有一個假的 BlueZ（`airdrop-bluez-shim`）接住 owly 的廣播內容，交給 Windows 用內建藍牙發出去（`ble-adv.exe`，WinRT `BluetoothLEAdvertisementPublisher`）。

### 為什麼要修補驅動

1. **WSL2 讀不到 firmware**：WSL2 核心的 firmware loader 讀的是 WSL 工具 VM 自己的根目錄，看不到發行版裡的 `/lib/firmware`。修補 [0001](wsl/patches/0001-rtw88-embed-rtw8821a-firmware.patch) 把 `rtw8821a_fw.bin` 直接編進模組。
2. **晶片「溫啟動」時 firmware 驗證失敗**：開機時 Windows 先碰過網卡，晶片裡還有 firmware 在跑，rtw88 就會 `failed to validate firmware`。rtw88 本來就有「清掉殘留 firmware」的步驟，但只用在 RTL8703B；修補 [0002](wsl/patches/0002-rtw88-reset-leftover-firmware-8821a.patch) 擴大到 8821A／8812A。

### owly 設定

owly 把 RTL8821AU 標為不能用（[owly #93](https://github.com/t4t5/owly/issues/93)：AWDL 能同步但沒有資料）。實測 **channel 6 + 關閉 Block-Ack 聚合 + 發送速率 `mcs3`** 之後兩個方向都能傳（[`wsl/owly/radio.toml`](wsl/owly/radio.toml)）。用 owly 預設的較快速率傳到 iPhone 時，傳到 64 KB–1.2 MB 就會被 iPhone 斷線；`mcs3`、24、12 Mbit/s 都能完整傳完 4.7 MB，其中 `mcs3` 最快（約 175–350 KB/s）。

## 需求

- Windows 11，已安裝 WSL2（`wsl --install`）
- 支援的 USB 網卡：用 rtw88 `rtw88_8821au` 驅動的 RTL8811AU／8821AU。預設認得 TP-Link `2357:011e`（T2U Nano，已驗證）、`2357:0120`（T2U Plus）、`2357:011f`（T2U）；其他網卡用 `-HwIds` 指定（驅動支援清單見核心 `rtw8821au.c`）
- 要傳東西到 iPhone：電腦要有藍牙並開啟
- iPhone：AirDrop 設為「**所有人（10 分鐘）**」，傳送時要解鎖

## 安裝

```powershell
git clone https://github.com/BFTing/wsl-drop
cd wsl-drop
powershell -ExecutionPolicy Bypass -File .\install.ps1
```

安裝程式會：裝 Ubuntu 24.04（沒有的話）與 usbipd-win、在 WSL 裡裝 owly、**下載對應版本的 WSL 核心原始碼並編譯修補過的 rtw88 驅動（第一次約 15–30 分鐘，暫時需要約 15 GB，編完會刪掉）**、安裝服務、從 GitHub Releases 下載預先編好的 `ble-adv.exe`（比對 SHA-256；失敗才改用 .NET SDK 自己編譯）、壓縮 WSL 磁碟檔、共享網卡給 WSL、設定登入自動啟動和「傳送到」選單。需要管理員權限的步驟（安裝 usbipd、共享網卡、壓縮磁碟）Windows 會跳出確認。

參數：`-InstallDir`、`-Distro`、`-RecvDir`、`-HwIds 'vvvv:pppp,…'`、`-Rebuild`、`-BuildBle`（自己編譯 ble-adv.exe）、`-NoCompact`（不壓縮 WSL 磁碟）。

## 使用

- **收**：iPhone 分享 → AirDrop → 選這台電腦（預設名稱是 WSL 的主機名稱，可在托盤「變更裝置名稱」）。
- **傳**：檔案右鍵 →「傳送到」→「iPhone (AirDrop)」。第一次會搜尋約 25 秒並讓你選 iPhone，之後會記住（托盤「選擇傳送對象」可換）。
- 托盤圖示：藍色＝就緒、灰色＝啟動中、紅色＝有問題（滑鼠移上去看原因）。

## 疑難排解

| 狀況 | 處理 |
|---|---|
| 托盤紅色「新 USB 孔需要共享」 | 托盤「共享網卡（需管理員）」 |
| 「找不到網卡」 | 拔插一次網卡；或托盤「重新連接網卡」 |
| 托盤紅色「WSL 核心已更新」 | 托盤「重新編譯驅動」（15–30 分鐘，背景執行）；或 `.\install.ps1 -Rebuild`。模組必須跟核心版本完全一致 |
| WSL 磁碟檔很大 | 托盤「壓縮 WSL 磁碟（需管理員）」。WSL 的 `ext4.vhdx` 只會變大不會縮小；WSL 內建的 sparse 模式因為可能損毀資料而預設停用，所以這裡用 fstrim + diskpart 壓縮 |
| 記憶體不夠 | 不用時按「暫停接收」：WSL 閒置後會關閉，釋放約 1.5 GB。也可以在 `%UserProfile%\.wslconfig` 用 `[wsl2]` `memory=2GB` 限制 |
| 傳大檔案 | 不會因為時間長就判定失敗，只有連續 3 分鐘沒有進度才算逾時 |
| iPhone 看不到這台電腦 | AirDrop 設回「所有人（10 分鐘）」（10 分鐘後會自動變回）；重開 iPhone |
| 傳送一直找不到 iPhone | 電腦藍牙要開；iPhone 解鎖 |
| 沒有提示視窗 | 托盤用自己的小視窗，不受 Windows 通知設定影響；確認托盤有在跑 |
| 想看記錄 | 托盤「開啟記錄」；WSL 裡 `airdrop-ctl logs` |

已知限制：channel 6 上 AWDL 拿到的時段少，速度不快；收到的連結不會存檔；同一個連結連續傳兩次只提示一次；睡眠喚醒的自動重接尚未實測。

**注意**：不要強制結束 `wsl.exe`（工作管理員結束、`timeout` 包著殺掉）。WSL 的 `/init` 在回覆寫到一半時被中斷會整個當掉，之後網卡也可能要拔插才會恢復。托盤選單「結束」是安全的。

## 安全性

- **自動接受**：接收端會自動接受檔案。iPhone 端只有在對方把 AirDrop 設成「所有人」時才找得到你，但**附近任何人**都可能傳檔案給這台電腦。不需要收的時候，用托盤「暫停接收」。
- **網路標記**：收到的檔案都會加上 Mark-of-the-Web（`Zone.Identifier`，ZoneId=3），跟瀏覽器下載的檔案一樣，Windows／Office 在執行或開啟前會警告。收到的 `.exe`、`.lnk`、Office 巨集檔請不要直接打開。
- **檔名**：由 owly 檢查（拒絕 `../`、絕對路徑、符號連結、裝置檔、`CON`／`COM1` 等 Windows 裝置名、RTL 反轉字元），並限制大小與數量。
- **連結**：只會開啟單純的 `http(s)://` 網址，而且要你自己點。
- **權限**：WSL 端的服務以 root 執行（owly 需要控制網卡）。托盤只透過 `wsl.exe --exec`（不經過 shell）呼叫 `airdrop-ctl`；`airdrop-ctl` 只接受托盤 outbox 裡的傳送請求、只傳 Windows 磁碟路徑。
- **下載驗證**：owly 的 `.deb` 與 `rtw8821a_fw.bin` 都會比對 SHA-256，不符就停止安裝。
- **藍牙**：傳送時電腦會發出 Apple 格式的 BLE 廣播，內容由 owly 產生（不含你的聯絡人資訊）。
- **usbipd**：網卡交給 WSL 後 Windows 就不能用它上網；若電腦有 UsbDk 之類的 USB 過濾驅動，需要 `bind --force`。

發現安全問題請開 GitHub issue（不要附上個人資料）。

## 解除安裝

```powershell
powershell -ExecutionPolicy Bypass -File .\uninstall.ps1
```

收到的檔案、WSL 發行版、usbipd-win 都會保留。

---

## English

**Experimental.** Verified on one PC only: Windows 11 (26200), WSL 2.7.8 (kernel 6.18.33.1), TP-Link Archer T2U Nano (`2357:011e`), iPhone.

**What it does:** receive files and links from iPhone/Mac (saved to `Downloads\AirDrop`, with a popup), send files and links to an iPhone (Explorer *Send to → iPhone (AirDrop)* or the tray menu), from a tray app that starts at logon and follows the adapter across reboots and USB ports.

**How:** the USB adapter is passed into WSL2 with usbipd-win; [owly](https://github.com/t4t5/owly) runs AWDL/AirDrop on it with a patched rtw88 driver. To send, the iPhone must first hear a BLE wake advert: a fake BlueZ in WSL captures owly's advert and the tray broadcasts it with Windows Bluetooth (`ble-adv.exe`).

**Driver patches** (GPL-2.0, against the WSL kernel's rtw88):
1. embed `rtw8821a_fw.bin` in the module, because WSL2's kernel firmware loader looks in the utility VM's root and never sees the distro's `/lib/firmware`;
2. reset firmware left running on a "warm" chip (Windows touched it at boot), which otherwise fails with `failed to validate firmware`. rtw88 already did this for the RTL8703B only.

**owly settings:** owly lists RTL8821AU as broken (owly #93). On channel 6 with Block-Ack aggregation off and `tx_rate = "mcs3"`, transfers work both ways. At owly's default (faster) rate, sends to the iPhone broke off after 64 KB–1.2 MB; mcs3, 24 and 12 Mbit/s all delivered a 4.7 MB file, mcs3 fastest (~175–350 KB/s).

**Housekeeping:** the 15 GB kernel build tree is deleted after the build, and the installer (or the tray's *壓縮 WSL 磁碟*) compacts WSL's `ext4.vhdx` with fstrim + diskpart, because WSL's own sparse mode is disabled as unsafe. Pausing reception lets WSL idle out and free its ~1.5 GB of memory. After a WSL kernel update the tray offers a one-click driver rebuild. `ble-adv.exe` is downloaded prebuilt from GitHub Releases (SHA-256 checked) so the .NET SDK isn't needed. Received folders are moved too, sends time out only after 3 minutes without progress, and the adapter is re-attached after sleep.

**Install:** `powershell -ExecutionPolicy Bypass -File .\install.ps1` in the repo folder. The first run builds the driver against your exact WSL kernel (15–30 min). After a WSL kernel update, run it again with `-Rebuild`. Requirements: Windows 11 + WSL2, an RTL8811AU/8821AU adapter (rtw88_8821au), Bluetooth for sending, and AirDrop set to *Everyone for 10 Minutes* on the iPhone. The tray UI is in Traditional Chinese.

**Don't kill `wsl.exe` clients** mid-call (Task Manager, `timeout`): WSL's `/init` can abort and take the WSL service down.

**Security:** the receiver auto-accepts, so anyone nearby can send you files while senders can see you. Pause receiving from the tray when you don't need it. Received files get Mark-of-the-Web (ZoneId=3), so Windows warns before running them. owly validates file names (no `../`, absolute paths, links, device files, Windows device names, RTL overrides) and limits sizes. Links are opened only if they are plain `http(s)` URLs and only when you click. WSL services run as root; the tray calls `airdrop-ctl` via `wsl.exe --exec` (no shell), and `airdrop-ctl` only takes send requests from the tray's outbox and only sends Windows drive paths. Downloads (owly `.deb`, firmware) are SHA-256 pinned.

## Credits & licenses

- This project's own code: [MIT](LICENSE).
- `wsl/patches/*.patch` modify the Linux kernel's rtw88 driver and are **GPL-2.0** (see [wsl/patches/LICENSE](wsl/patches/LICENSE)).
- [owly](https://github.com/t4t5/owly) (MIT): AWDL and AirDrop. Installed from its release `.deb`, not bundled.
- [usbipd-win](https://github.com/dorssel/usbipd-win) (GPL-3.0): USB passthrough to WSL. Installed with winget, not bundled.
- [rtw88](https://git.kernel.org/) / [WSL2-Linux-Kernel](https://github.com/microsoft/WSL2-Linux-Kernel) (GPL-2.0): built locally from source.
- `rtw8821a_fw.bin` from [linux-firmware](https://git.kernel.org/pub/scm/linux/kernel/git/firmware/linux-firmware.git) (Realtek's redistributable firmware licence): downloaded at build time, not in this repo.
- The fake-BlueZ approach for the BLE wake advert follows [WinDrop](https://github.com/coos88/windrop) (MIT). The tray menu was inspired by [DropBridge](https://github.com/ndpyzwy-0w0/DropBridge).
- AirDrop, iPhone and Mac are trademarks of Apple Inc. This project is not affiliated with Apple.
