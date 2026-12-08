# ROUND12 L3 R2 · G1–G7 一次性前置门槛结果

- 生成时间：2026-12-08 10:39:06
- 总体结论：**ALL_PASS**（launchAuthorized=True）
- 说明：本门槛只读，未启动 EXE；G1–G7 全部 PASS 后才进入阶段 C 的唯一一次受控运行。

| 门槛 | 结论 | 证据 | 细节 |
|---|---|---|---|
| G1 | PASS | bin\ClashAutoNode-v2.6.11.0.exe | size=505856 sha=292E42F058F0C3717D626EF2A898BD98861249CAA2234E1F4A3E27A12608D219 expected=292E42F058F0C3717D626EF2A898BD98861249CAA2234E1F4A3E27A12608D219 |
| G2 | PASS | user_prepare_20261208-103238.json | user=ClashAutoNodeL3 admin=False dataDir=C:\Users\ClashAutoNodeL3\AppData\Local\ClashAutoNode-L3\data writable=True configOnDisk=True launcherSetsEnv=True |
| G3 | PASS | prod_compare_data_pre_20261208-103551.json; prod_compare_runtime_pre_20261208-103551.json | testRuntime=C:\Users\ClashAutoNodeL3\AppData\Local\ClashAutoNode\runtime\2.6.11.0-f04-5ae59e87 core=True; prodData=IDENTICAL(139/139); prodRuntime=IDENTICAL(130/130); a3ProdAccess=ACCESS_DENIED/ACCESS_DENIED |
| G4 | PASS | setup_user_20261208-101703.json | standardUser=True enabled=True isAdminMember=False; runningClashProcesses=0; 9091listeners=1 |
| G5 | PASS | measure_network.ps1; gateway.log | meterScript=True gateway9091=True budget=20MB/10min warn=16MB; controller-plane bytes parsed from gateway.log (external L0 estimated, C3 disabled) |
| G6 | PASS | config.v2.json; gateway.log | controller=http://127.0.0.1:9091 AutoRun=False SaveConfig=True GuardEnabled=False ObserveOnly=True CloseAction=exit autoSwitchAllOff=True; forwardGet=30 forwardNonGet=0 localReject=1 localDeny=1; C3=DISABLED(no bandwidth job; AutoRun=false) |
| G7 | PASS | user_prepare_20261208-103238.json; gateway.log | a3=DPAPI_OK/decrypt=True/len=10; configPrefix=dpapi; gatewayVersion200=True; authHeaderInLog=False |

## 备注
- Configuration-only launch (Secret entry) already occurred 10:30-10:32 and is NOT counted in the formal 10min/20MB run; its read-only GET traffic is disclosed in gateway.log.
- A3 runtimeExistsBefore=false is a path-name artifact: actual unpacked dir is runtime\2.6.11.0-f04-5ae59e87 (G3 uses the stamped directory).
- Secret plaintext was briefly visible in a user screenshot/chat; it was never written to evidence. Owner may rotate it after the test.