# Factorio 蓝图助手

Factorio 蓝图读取、布局求解和游戏内操作原型。桥接层使用 Python 与 Lua。设计与验收用例见 [接口合同](mcp-contract.md) 和 [M3 测试矩阵](m3-test-matrix.md)。

## 离线测试

在仓库根目录运行，第二条使用 Lua 5.2。

```sh
python m3-test/codec_reversible.py
lua m3-test/run.lua
```

归档时蓝图编解码往返通过，Lua 5.2 离线套件 29 项通过。实际游戏内的蓝图可读性与多人交互须另行验证。

## 恢复工程

- m1-mods 包含完整的 factorio-llm-mcp 模组。Space Age 与基础版代码相同，切换时参考 space-age/mod-list.json。mods/poc0-smoke_0.1.0 是早期测试和离线适配层依赖。
- bridge 保存 RCON 客户端与分阶段诊断。运行前自备 Factorio、独立测试存档、写入目录和 RCON 密码。诊断脚本通过 --password 接收参数，仓库没有预设密码。
- m1-offline、m1-test、m2-poc、pocA、pocB 和 performance 为各阶段实验。旧版运行器预期 tools/lua524/lua52.exe，部分测试需另行导出蓝图、原型与配方数据。
- 不包含游戏、个人存档、玩家蓝图库、服务器配置、二进制工具或实际运行日志。

引擎使用 [Interpose](https://gitlab.com/barrystaes/interpose) 的 2c14956 版本，保留 [MIT 许可](licenses/Interpose-LICENSE)。需要完整上游工程的早期实验使用 interpose-src 目录。dkjson 的许可随 Lua 源码保留。
