## 兼容性/兜底

功能/代码优化不应该考虑过往的兼容性，不能因为保证无效的过往兼容而多写兼容性代码

## 代码质量

在需求开发过程中，如果看出代码质量需要提高，可以relentlessly建议进行重构，在越早期发现的问题越容易解决、收益也越高。

## 布局

应考虑主流不同型号的 iOS 设备、不能只依赖单一型号的屏幕分辨率进行 UI 布局

## OpenSpec

所有 OpenSpec change 的 proposal、design、specs 和 tasks 均应使用中文描述。OpenSpec 语法要求的固定关键字、模型 ID、API 路径、代码标识符及其他不应翻译的技术名称保留原文。
- If using MobileBuildMCP, use the installed MobileBuildMCP skill before calling MobileBuildMCP tools.
