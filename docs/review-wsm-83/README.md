# WSM-83 全屏播放进度

iPhone 16 Pro，iOS 27.3，默认字号，RJ01712782 在线首轨。每次运行保持同一进程和全屏视图。临时 Debug 入口直接打开在线详情，降低播放器音量，约每 100 毫秒只读记录播放位置。截图只保留播放控件区域，横向原尺寸。

[修复前采样](red/results.txt) 与 [修复后采样](green/results.txt) 中的 UI 来自截图，AV 和 model 为截图前最新一条 AVPlayer 与应用模型采样，单位为秒。thumb 为滑块中心的横坐标，expected 为按当前时长和模型位置换算的横坐标。截图与采样有时间差，取时间误差小于 2 秒、滑块误差小于 1.2 像素、模型与 AV 差小于 1 秒为通过。

| 操作 | 修复前 | 修复后 |
| --- | --- | --- |
| 拖回零，立刻切设置约 12 秒再回 | ![](red/zeroBga.png) ![](red/zeroBgb.png) | ![](green/zeroBga.png) ![](green/zeroBgb.png) |
| 拖至中点，立刻切设置约 12 秒再回 | ![](red/midBga.png) ![](red/midBgb.png) | ![](green/midBga.png) ![](green/midBgb.png) |
| 拖回零，留在前台 | ![](red/zeroa.png) ![](red/zerob.png) | ![](green/zeroa.png) ![](green/zerob.png) |
| 拖至中点，留在前台 | ![](red/mida.png) ![](red/midb.png) | ![](green/mida.png) ![](green/midb.png) |

其他记录中，full 和 control 是无拖动对照，rapid 和 burst 是连续三次拖动，paused 和 pausedSeek 是暂停与暂停时拖回零，resumed 是继续播放。a 和 b 分别是操作后首次截图和约 7 秒后的截图。
