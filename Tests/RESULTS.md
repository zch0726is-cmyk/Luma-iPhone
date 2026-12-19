# 映光 0.2 测试记录

## 在 Windows 上已执行

将工程中 Light.h 的同一套测光、色彩和评分函数通过 WebCore.c 编译为 WebAssembly，在 Node.js 中执行 verify-core.cjs。共 1,552 项断言通过，多数为色彩查找表采样点的数值范围与灰阶单调性检查。测试使用程序生成的色块和棋盘格，不代表 1,552 张实拍照片。

| 受控输入 | 测量结果 |
| --- | --- |
| 144 × 192 灰度画面，中央四分之一亮度 68，其余 252，提供中心人脸框 | 旧版曝光规则 −0.45 EV，新版约 +0.19 EV |
| 同样画面，移除人脸和主体标记 | 新版约 −0.28 EV |
| 有人脸框的上述图像，运行自动琥珀调色 | 中心亮度 68 → 109，背景角点 252 → 234 |
| 人脸质量分同为 0.7，强边缘与弱边缘棋盘格 | 优选评分分别为 0.744、0.587 |
| 不同面积的两个模拟人脸区域，亮度 55 和 180 | 综合测光亮度约 0.402，范围为 0 至 1 |

曝光补偿是给相机的目标建议。此处调色结果以同一份原始测试数据计算，未模拟物理曝光变化。以上没有使用真实相机、人脸检测、iPhone 图像传感器或苹果系统的光学处理。

另检查了整体亮度变化与运动区分、暗光、亮脸、丢失人脸惩罚、主体活动时的补偿限制、不同亮度和五种映射下的颜色范围。浏览器交互测试通过，覆盖 320 × 568、375 × 667、390 × 844 和 1440 × 900，验证风格切换、本地导入、手动人脸框、按住查看原图、倒计时取消和 JPEG 导出。

## 复现算法检查

使用 Zig 0.14.1 和 Node.js，在 Tests 目录下执行下列命令。构建与测试不需要上传图片。

```sh
zig build-exe -target wasm32-freestanding -O ReleaseFast -fno-entry \
  --export=buffer --export=region --export=measure --export=flags \
  --export=rankPhoto --export=difference --export=paint --export=cube \
  --export-memory -femit-bin=light.wasm -cflags -Wall -Wextra -Werror -- WebCore.c
node verify-core.cjs light.wasm
```

## 尚未在 Apple 环境完成

Swift 源文件在 Windows 上只做了语法解析。Xcode 类型检查、Swift 与 C 桥接、Tests/main.swift 构图断言、Vision 模型效果、相机控制键、真实测光变化、Core Image 查找表渲染和双帧拍摄时序仍需 Mac 与 iPhone 验证。浏览器直接计算像素，原生版采用查找表插值和 Core Image 蒙版，二者会有细微差别。

[Apple Vision 人脸拍摄质量](https://developer.apple.com/documentation/vision/selecting-a-selfie-based-on-capture-quality) · [AVFoundation 拍摄质量优先级](https://developer.apple.com/documentation/avfoundation/avcapturephotooutput/maxphotoqualityprioritization)
