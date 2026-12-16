using System.Text;
using System.Net;
using System.Security.Cryptography;
using System.Text.Json;
using System.Text.Json.Nodes;
using TunHotspot.Core;

internal static class KumiryoConfigTests
{
    public static async Task RunReviewChecks(Action<bool, string> check)
    {
        CheckEvaluation(check);
        var template = KumiryoConfigPlan.Embedded("0.2.6");
        var before = Fixture(template);
        var config = KumiryoConfigPlan.Settings(before);
        var local = config["patchClashConfig"]!["dns"]!.AsObject();
        foreach (var key in KumiryoConfigPlan.DnsSelectionKeys) local[key] = new JsonArray("192.0.2.53");
        before["flutter.config"] = config.ToJsonString();
        var patch = template.Settings["patchClashConfig"]!.AsObject();
        patch["dns"] = null;
        Reject(() => KumiryoConfigPlan.Differences(config, template), check, "开启保留时预览拒绝显式空 DNS");
        Reject(() => KumiryoConfigPlan.PolicyPreservedArrayCount(config, template), check, "无效 DNS 不显示虚假保留数");
        Reject(() => KumiryoConfigPlan.Merge(before, template), check, "实际合并拒绝显式空 DNS");
        patch["dns"] = new JsonArray();
        Reject(() => KumiryoConfigPlan.Merge(before, template), check, "保留时不接受数组替代 DNS 对象");
        patch.Remove("dns");
        JsonNode? MergedDns() => KumiryoConfigPlan.Settings(KumiryoConfigPlan.Merge(before, template))["patchClashConfig"]!["dns"];
        check(KumiryoConfigPlan.PolicyPreservedArrayCount(config, template) == 0 &&
            JsonNode.DeepEquals(local, MergedDns()), "模板缺少 DNS 时按未管理字段保留，不重复计数");
        var proposed = new JsonObject();
        patch["dns"] = proposed;
        foreach (var key in KumiryoConfigPlan.DnsSelectionKeys) proposed[key] = new JsonArray();
        check(KumiryoConfigPlan.PolicyPreservedArrayCount(config, template) == 3 &&
            JsonNode.DeepEquals(local, MergedDns()) && !KumiryoConfigPlan.Differences(config, template)
                .Any(x => x.Path.StartsWith("/patchClashConfig/dns/")), "模板空列表不覆盖三组非空本机选择");
        local["nameserver"] = new JsonArray();
        proposed["nameserver"] = new JsonArray("192.0.2.54");
        before["flutter.config"] = config.ToJsonString();
        check(KumiryoConfigPlan.PolicyPreservedArrayCount(config, template) == 2 &&
            JsonNode.DeepEquals(MergedDns()!["nameserver"], proposed["nameserver"]) &&
            KumiryoConfigPlan.Differences(config, template).Any(x => x.Path == "/patchClashConfig/dns/nameserver"),
            "本机空列表按预览写入，不计为保留");
        proposed["newOptional"] = null;
        var applied = KumiryoConfigPlan.Merge(before, template);
        check(JsonNode.DeepEquals(before, KumiryoConfigPlan.RestoreBetween(before, before, applied)), "生产恢复入口接受原状");
        var partial = (JsonObject)applied.DeepClone();
        var partialConfig = KumiryoConfigPlan.Settings(partial);
        partialConfig["patchClashConfig"]!["dns"]!.AsObject().Remove("newOptional");
        partial["flutter.config"] = partialConfig.ToJsonString();
        Reject(() => KumiryoConfigPlan.RestoreBetween(partial, before, applied), check, "生产恢复拒绝部分回退后的缺键与 null 冲突");
        var current = (JsonObject)applied.DeepClone();
        current["other.plugin"] = "updated";
        var restored = KumiryoConfigPlan.RestoreBetween(current, before, applied);
        check(JsonNode.DeepEquals(config, KumiryoConfigPlan.Settings(restored)) &&
            KumiryoConfigPlan.ProtectedContentEqual(current, restored), "生产恢复还原变更和缺键并保留后续无关更新");
        var checks = KumiryoConfiguration.VerifyModules(KumiryoConfigPlan.Settings(applied), template);
        check(checks.Count == 9 && checks.All(x => x.Detail.Contains("所选模板声明字段")), "九模块明细限定所选模板声明字段");
        checks.AddRange([new("版本", "通过", ""), new("客户端", "待核对", ""), new("内核逐字段读回", "待核对", ""),
            new("TUN 网卡", "不适用", ""), new("恢复文件读回", "通过", "")]);
        string summary = KumiryoTemplateStatus.CheckSummary(checks);
        check(summary.Contains("运行核验 3 项，2 项待处理") && summary.Contains("范围与版本 1 项") &&
            summary.Contains("恢复核验 1 项") && summary.Contains("9 / 9"), "运行、版本、恢复各自计数，不适用不算待处理");
        using var lifetime = new CancellationTokenSource();
        var started = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        using var release = new ManualResetEventSlim();
        var read = KumiryoTemplateStatus.ReadForPageAsync(() =>
        {
            started.SetResult();
            if (!release.Wait(TimeSpan.FromSeconds(5))) throw new TimeoutException();
            return "late";
        }, lifetime.Token);
        await started.Task.WaitAsync(TimeSpan.FromSeconds(5));
        lifetime.Cancel();
        lifetime.Dispose();
        release.Set();
        try { await read; throw new Exception("关闭后仍交付结果"); }
        catch (OperationCanceledException) { check(true, "慢读取未结束时关闭页面并释放令牌源，丢弃迟到结果"); }
    }

    private static void CheckEvaluation(Action<bool, string> check)
    {
        foreach (bool preserveRules in new[] { false, true })
        foreach (bool localRules in new[] { false, true })
        {
            var settings = new JsonObject();
            foreach (var module in KumiryoConfigPlan.Modules)
                settings[module.Key] = module.Key == "overrideDns" ? JsonValue.Create(true)
                    : module.Key == "globalAddedRules" ? new JsonArray(new JsonObject
                    { ["value"] = "DOMAIN,template.example.test,DIRECT" }) : new JsonObject();
            settings["appSettingProps"] = new JsonObject
            {
                ["optionalNull"] = null,
                ["nested"] = new JsonObject { ["missingNull"] = null, ["existingNull"] = null }
            };
            settings["networkProps"]!["bypassDomain"] = new JsonArray("template.example.test");
            var dns = new JsonObject();
            foreach (string key in KumiryoConfigPlan.DnsSelectionKeys) dns[key] = new JsonArray("192.0.2.53");
            settings["patchClashConfig"]!["dns"] = dns;
            var template = new KumiryoTemplate
            {
                SourceVersion = "0.2.6", PreserveExistingRules = preserveRules,
                PreserveDnsSelection = true, Settings = settings
            };
            var config = (JsonObject)settings.DeepClone();
            config["globalAddedRules"] = localRules ? new JsonArray(new JsonObject
                { ["value"] = "DOMAIN,local.example.test,DIRECT" }) : new JsonArray();
            config["appSettingProps"]!.AsObject().Remove("optionalNull");
            config["appSettingProps"]!["nested"]!.AsObject().Remove("missingNull");
            config["appSettingProps"]!["unmanaged"] = new JsonObject { ["enabled"] = true, ["names"] = new JsonArray("example.test") };
            config["networkProps"]!["bypassDomain"] = new JsonArray("local.example.test");
            foreach (string key in KumiryoConfigPlan.DnsSelectionKeys)
                config["patchClashConfig"]!["dns"]![key] = new JsonArray("198.51.100.53");
            string configBefore = config.ToJsonString(), templateBefore = Contract.Encode(template);
            var evaluation = KumiryoConfigPlan.Evaluate(config, template);
            check(evaluation.Differences.SequenceEqual(KumiryoConfigPlan.Differences(config, template)) &&
                evaluation.UnmanagedTargetFieldCount == KumiryoConfigPlan.UnmanagedTargetFieldCount(config, template) &&
                evaluation.PolicyPreservedArrayCount == KumiryoConfigPlan.PolicyPreservedArrayCount(config, template),
                $"单次评估与严格公开入口一致（规则保留 {preserveRules}，本机非空 {localRules}）");
            check(evaluation.Differences.Any(x => x.Path == "/appSettingProps/optionalNull" && x.Before == "未设置" && x.After == "显式空值") &&
                evaluation.Differences.Any(x => x.Path == "/appSettingProps/nested/missingNull") &&
                evaluation.Differences.All(x => x.Path != "/appSettingProps/nested/existingNull") &&
                evaluation.Differences.Any(x => x.Path == "/networkProps/bypassDomain" && x.After.Contains("元素内容不同")),
                "评估区分缺键、显式 null 与同长数组内容变化");
            check(evaluation.UnmanagedTargetFieldCount == 2 &&
                evaluation.PolicyPreservedArrayCount == (preserveRules && localRules ? 4 : 3) &&
                evaluation.Differences.All(x => !x.Path.StartsWith("/patchClashConfig/dns/")) &&
                evaluation.Differences.Any(x => x.Path == "/globalAddedRules") == !(preserveRules && localRules),
                "评估保留未知字段计数、规则策略和三组 DNS 语义");
            var before = new JsonObject { ["flutter.config"] = configBefore, ["synthetic.marker"] = "keep" };
            var merged = KumiryoConfigPlan.Merge(before, template);
            var actual = KumiryoConfigPlan.Settings(merged);
            check(KumiryoConfigPlan.Differences(actual, template).Count == 0 &&
                KumiryoConfigPlan.ProtectedContentEqual(before, merged) &&
                KumiryoConfigPlan.DnsSelectionKeys.All(key => JsonNode.DeepEquals(config["patchClashConfig"]!["dns"]![key], actual["patchClashConfig"]!["dns"]![key])) &&
                JsonNode.DeepEquals(actual["appSettingProps"]!["unmanaged"], config["appSettingProps"]!["unmanaged"]),
                "评估对应真实合并结果且不改变保留内容");
            check(configBefore == config.ToJsonString() && templateBefore == Contract.Encode(template),
                "评估及入口对照不修改输入字节");
            string firstResult = JsonSerializer.Serialize(evaluation);
            config["appSettingProps"]!["optionalNull"] = null;
            template.Settings["networkProps"]!["bypassDomain"] = new JsonArray("updated.example.test");
            config["appSettingProps"]!["nextLocalField"] = true;
            var next = KumiryoConfigPlan.Evaluate(config, template);
            check(next.Differences.All(x => x.Path != "/appSettingProps/optionalNull") &&
                next.UnmanagedTargetFieldCount == 3 && firstResult == JsonSerializer.Serialize(evaluation) &&
                next.Differences.SequenceEqual(KumiryoConfigPlan.Differences(config, template)),
                "连续评估使用最新输入，旧结果不持有可变 JSON 引用");
            check(evaluation.Differences is ICollection<KumiryoDifference> { IsReadOnly: true },
                "评估差异集合不可修改");
        }

        var invalid = KumiryoConfigPlan.Embedded("0.2.6");
        var target = (JsonObject)invalid.Settings.DeepClone();
        foreach (Action<KumiryoTemplate> corrupt in new Action<KumiryoTemplate>[]
        {
            t => t.Settings.Remove("themeProps"),
            t => t.Settings["appSettingProps"]!["secret"] = "synthetic-only",
            t => t.Settings["patchClashConfig"]!["dns"] = null,
            t => t.Settings["globalAddedRules"] = new JsonArray(new JsonObject { ["value"] = "bad\nrule" })
        })
        {
            var broken = Contract.Decode<KumiryoTemplate>(Contract.Encode(invalid));
            corrupt(broken);
            Reject(() => KumiryoConfigPlan.Evaluate(target, broken), check, "新评估入口严格拒绝无效模板");
            Reject(() => KumiryoConfigPlan.Validate(broken), check, "独立验证入口继续拒绝无效模板");
            Reject(() => KumiryoConfigPlan.Differences(target, broken), check, "公开差异入口继续拒绝无效模板");
            Reject(() => KumiryoConfigPlan.UnmanagedTargetFieldCount(target, broken), check, "公开未管理计数继续拒绝无效模板");
            Reject(() => KumiryoConfigPlan.PolicyPreservedArrayCount(target, broken), check, "公开保留计数继续拒绝无效模板");
        }
    }

    public static async Task RunRecoveryChecks(Action<bool, string> check)
    {
        var fixture = Directory.CreateTempSubdirectory("TunHotspot-restore-");
        var previous = KumiryoConfiguration.FixtureRoot.Value;
        KumiryoConfiguration.FixtureRoot.Value = fixture.FullName;
        try
        {
            Directory.CreateDirectory(Path.Combine(fixture.FullName, "diagnostics"));
            var target = new KumiryoTarget
            {
                Preferences = Path.Combine(fixture.FullName, "shared_preferences.json"),
                Executable = Path.Combine(fixture.FullName, "kumiryo.exe"),
                Version = "0.2.6"
            };
            var fake = new FakeClient(target);
            var runner = new KumiryoJobRunner(fake, t => KumiryoConfiguration.ValidateTarget(t, executable: false));
            var template = KumiryoConfigPlan.Embedded(target.Version);
            var before = Fixture(template);
            var settings = KumiryoConfigPlan.Settings(before);
            settings["patchClashConfig"]!["dns"]!["nameserver"] = new JsonArray("192.0.2.10");
            before["flutter.config"] = settings.ToJsonString();
            var legacy = Contract.Decode<KumiryoTemplate>(Contract.Encode(template));
            legacy.Settings["patchClashConfig"]!["dns"] = null;
            var after = (JsonObject)before.DeepClone();
            var changed = KumiryoConfigPlan.Settings(after);
            changed["patchClashConfig"]!["dns"] = null;
            after["flutter.config"] = changed.ToJsonString();
            JsonObject Read() => KumiryoConfigPlan.ReadPreferences(File.ReadAllText(target.Preferences));
            string Save(KumiryoTemplate source, string? device = null)
            {
                var op = new KumiryoOperation
                {
                    Target = target, Template = source,
                    ExpectedHash = Contract.Hash(File.ReadAllText(target.Preferences))
                };
                if (device is not null) op.DeviceId = device;
                Directory.CreateDirectory(KumiryoConfiguration.JobFolder(op.Id));
                return KumiryoConfiguration.SaveOperation(op);
            }
            string PersistLegacy(bool interrupted)
            {
                File.WriteAllText(target.Preferences, before.ToJsonString());
                string id = Save(legacy);
                string folder = KumiryoConfiguration.JobFolder(id);
                KumiryoPrivateFiles.Protect(Path.Combine(folder, "before.dpapi"), before.ToJsonString());
                KumiryoPrivateFiles.Protect(Path.Combine(folder, "after.dpapi"), after.ToJsonString());
                var report = KumiryoConfiguration.ReadReport(id)!;
                report.BackupReady = report.WriteStarted = report.ClientWasRunning = true;
                report.Written = report.Success = report.Finished = !interrupted;
                KumiryoConfiguration.Save(report);
                File.WriteAllText(target.Preferences, after.ToJsonString());
                return id;
            }
            await CheckDnsReview(target, template, before, fake, runner, check);
            string written = PersistLegacy(false);
            Reject(() => KumiryoConfiguration.ReadOperation(written), check, "历史 DNS 空节点不能用于新的应用操作");
            check(KumiryoConfiguration.ReadOperation(written, recovery: true).Id == written, "旧请求通过恢复专用结构检查");
            string wrong = Save(legacy, device: "foreign");
            Reject(() => KumiryoConfiguration.ReadOperation(wrong, recovery: true), check, "旧恢复入口保持设备身份约束");
            var malformed = Contract.Decode<KumiryoTemplate>(Contract.Encode(legacy));
            malformed.Settings.Remove("vpnProps");
            string invalid = Save(malformed);
            Reject(() => KumiryoConfiguration.ReadOperation(invalid, recovery: true), check, "旧恢复入口仍拒绝缺少模块的记录");
            var restore = KumiryoConfiguration.PrepareRestore(written, false, t => KumiryoConfiguration.ValidateTarget(t, executable: false));
            Directory.CreateDirectory(KumiryoConfiguration.JobFolder(restore.Id));
            string manual = KumiryoConfiguration.SaveOperation(restore);
            KumiryoConfiguration.SetCaller(manual);
            check(await runner.Run(manual) == 0 && KumiryoConfiguration.ReadReport(written)!.Restored &&
                JsonNode.DeepEquals(Read(), before), "手动恢复经持久化请求和加密备份还原旧版 DNS 覆写");
            string interrupted = PersistLegacy(true);
            KumiryoConfiguration.SetCaller(interrupted, recovery: true);
            check(await runner.Recover(interrupted) == 0 && KumiryoConfiguration.ReadReport(interrupted)!.Restored &&
                JsonNode.DeepEquals(Read(), before), "中断恢复经原请求和加密备份还原旧版 DNS 覆写");
            string conflict = PersistLegacy(true);
            var newer = KumiryoConfigPlan.Settings(after);
            newer["patchClashConfig"]!["dns"] = new JsonObject { ["nameserver"] = new JsonArray("192.0.2.30") };
            var modified = (JsonObject)after.DeepClone();
            modified["flutter.config"] = newer.ToJsonString();
            File.WriteAllText(target.Preferences, modified.ToJsonString());
            int stops = fake.Stops;
            check(await runner.Recover(conflict) == 1 && stops == fake.Stops && JsonNode.DeepEquals(Read(), modified),
                "历史恢复遇到后续冲突在退出前停止，不覆盖新设置");

            File.WriteAllText(target.Preferences, before.ToJsonString());
            fake.ChangeDnsAtNextStart = true;
            string drift = Save(template);
            int exit = await runner.Run(drift);
            var outcome = KumiryoConfiguration.ReadReport(drift)!;
            check(exit != 0 && outcome is { Finished: true, Success: false, FileComplete: false, RuntimeComplete: false, Restored: false }
                && outcome.Checks.Any(x => x.Name == "DNS 选择保留" && x.State == "待核对"), "客户端重开后非空 DNS 从 A 变为 B，未标记完整或成功");
            check(fake.Stops == stops + 1 && JsonNode.DeepEquals(KumiryoConfigPlan.Settings(Read())["patchClashConfig"]!["dns"]!["nameserver"],
                new JsonArray("192.0.2.20")) && KumiryoConfigPlan.ProtectedContentEqual(before, Read()),
                "保留客户端后续 DNS 选择和非模板内容，未触发二次退出或回写");
            var blocked = new KumiryoPreview { Blocks = ["fixture failure"] };
            check(KumiryoTemplateStatus.AdministratorDifferences(blocked).Contains("不可用") &&
                !KumiryoTemplateStatus.AdministratorDifferences(new()).Contains("0 处差异") &&
                blocked.Blocks.Single() == "fixture failure", "预览失败或未完成时不显示零差异且保留错误");
            string previewId = Guid.NewGuid().ToString("N");
            var previewFolder = Directory.CreateDirectory(Path.Combine(fixture.FullName, "previews", previewId));
            File.WriteAllText(Path.Combine(previewFolder.FullName, "response.json"), Contract.Encode(new KumiryoPreview()));
            check(!KumiryoConfiguration.ReadAdministratorPreview(previewId).CanApply, "未完成的管理员响应禁止进入写入流程");
            CheckAdministratorPreview(previewId, previewFolder.FullName, target, template, check);
        }
        finally
        {
            KumiryoConfiguration.FixtureRoot.Value = previous;
            fixture.Delete(true);
        }
    }

    private static void CheckAdministratorPreview(string id, string folder, KumiryoTarget target,
        KumiryoTemplate template, Action<bool, string> check)
    {
        var complete = new KumiryoPreview
        {
            Target = target, FileHash = Contract.Hash("fixture"), TemplateHash = KumiryoConfigPlan.TemplateHash(template),
            Checks = KumiryoConfiguration.VerifyModules(template.Settings, template),
            UnmanagedTargetFieldCount = 0, PolicyPreservedArrayCount = 3
        };
        complete.Checks.Add(new("账号、订阅与登录信息", "通过", "保留"));
        complete.Checks.Add(new("版本", "通过", "0.2.6"));
        KumiryoPreview Read(string json)
        {
            File.WriteAllText(Path.Combine(folder, "response.json"), json);
            return KumiryoConfiguration.ReadAdministratorPreview(id);
        }
        string valid = Contract.Encode(complete);
        var empty = Read(valid);
        check(empty.CanApply && KumiryoTemplateStatus.AdministratorDifferences(empty).Contains("0 处差异"),
            "管理员响应明确空数组且全部检查一致时允许零差异");
        void Block(string reason, Action<JsonObject> change)
        {
            var response = JsonNode.Parse(valid)!.AsObject();
            change(response);
            var blocked = Read(response.ToJsonString());
            check(!blocked.CanApply && blocked.Blocks.Count > 0 &&
                KumiryoTemplateStatus.AdministratorDifferences(blocked).Contains("不可用") &&
                KumiryoAdministratorState.Completed(blocked).Preview is null, reason + "时隐藏数量并禁用应用");
        }
        Block("缺失差异数组", r => r.Remove("differences"));
        Block("差异数组为 null", r => r["differences"] = null);
        Block("差异包含 null", r => r["differences"]!.AsArray().Add((JsonNode?)null));
        Block("计数为负", r => r["unmanagedTargetFieldCount"] = -1);
        Block("保留计数超限", r => r["policyPreservedArrayCount"] = 5);
        Block("重复模块", r => r["checks"]![0] = r["checks"]![1]!.DeepClone());
        Block("缺少模块检查", r => r["checks"]!.AsArray().RemoveAt(1));
        Block("版本未通过", r => r["checks"]![10]!["state"] = "待核对");
        Block("声明可用性矛盾", r => r["canApply"] = false);
        Block("文件指纹缺失", r => r.Remove("fileHash"));
        Block("差异为空但模块待配置", r => r["checks"]![0]!["state"] = "待配置");
        Block("模块通过但存在差异", r => r["differences"]!.AsArray().Add(
            JsonSerializer.SerializeToNode(new KumiryoDifference("/overrideDns", "关", "开"), Contract.Json)));
        Block("未知模块出现差异", r => r["differences"]!.AsArray().Add(
            JsonSerializer.SerializeToNode(new KumiryoDifference("/unknown", "关", "开"), Contract.Json)));
        check(!Read(valid.Insert(1, "\"differences\":[],")).CanApply, "重复差异字段不可用于确认");

        complete.Differences = [new("/overrideDns", "关", "开")];
        complete.Checks[0] = KumiryoConfiguration.ModuleChecks(complete.Differences)[0];
        var changes = Read(Contract.Encode(complete));
        check(changes.CanApply && KumiryoTemplateStatus.AdministratorDifferences(changes).Contains("1 处差异"),
            "单项变更与模块汇总相符时可预览");
        complete.Checks[0] = complete.Checks[0] with { Detail = "所选模板声明字段有 2 处差异。" };
        check(!Read(Contract.Encode(complete)).CanApply, "模块差异数量矛盾时禁止应用");

        var state = KumiryoAdministratorState.Completed(Read(Contract.Encode(new KumiryoPreview { Blocks = ["旧阻塞"] })));
        check(state.Preview is null && state.BlockingReasons == "旧阻塞", "保留本次返回的具体阻塞原因");
        state = KumiryoAdministratorState.Waiting;
        check(state.Preview is null && state.BlockingReasons == "", "新核验开始时清除旧理由与可应用结果");
        foreach (var (error, expected) in new (Exception, string)[]
        {
            (new System.ComponentModel.Win32Exception(1223), "已取消"),
            (new OperationCanceledException(), "超时"),
            (new InvalidOperationException("新失败"), "新失败")
        })
        {
            state = KumiryoAdministratorState.Failed(error);
            check(state.Preview is null && !state.BlockingReasons.Contains("旧阻塞") &&
                (state.Title + state.BlockingReasons).Contains(expected), expected + "时仅显示当前原因且禁止应用");
        }
        state = KumiryoAdministratorState.Completed(changes);
        check(state.Preview?.CanApply == true && state.BlockingReasons == "", "重新核验成功后仅使用新结果");
    }

    private static async Task CheckDnsReview(KumiryoTarget target, KumiryoTemplate template, JsonObject before,
        FakeClient fake, KumiryoJobRunner runner, Action<bool, string> check)
    {
        KumiryoPreview Preview() => new()
        {
            Target = target, TemplateHash = KumiryoConfigPlan.TemplateHash(template),
            FileHash = Contract.Hash(File.ReadAllText(target.Preferences))
        };
        string Save(KumiryoOperation operation)
        {
            Directory.CreateDirectory(KumiryoConfiguration.JobFolder(operation.Id));
            return KumiryoConfiguration.SaveOperation(operation);
        }
        bool KeepsB() => JsonNode.DeepEquals(KumiryoConfigPlan.Settings(
            KumiryoConfigPlan.ReadPreferences(File.ReadAllText(target.Preferences)))["patchClashConfig"]!["dns"]!["nameserver"],
            new JsonArray("192.0.2.20"));
        async Task<KumiryoReport> Drift()
        {
            File.WriteAllText(target.Preferences, before.ToJsonString());
            fake.ChangeDnsAtNextStart = true;
            string id = Save(KumiryoConfiguration.PrepareOperation(Preview(), template));
            int exit = await runner.Run(id);
            var report = KumiryoConfiguration.ReadReport(id)!;
            check(exit == 1 && report.NeedsDnsReview && KeepsB() && KumiryoConfiguration.PendingOperation()?.Id == id,
                "DNS 从 A 变为 B 后保留 B，历史记录阻止继续应用和安装");
            return report;
        }
        var pending = await Drift();
        for (int i = 0; i < 31; i++)
        {
            var newer = new KumiryoReport { Id = Guid.NewGuid().ToString("N"), Finished = true };
            Directory.CreateDirectory(KumiryoConfiguration.JobFolder(newer.Id));
            KumiryoConfiguration.Save(newer);
        }
        check(KumiryoConfiguration.History().First().Id == pending.Id, "较早的待核对操作在历史记录上限内可见");
        Reject(() => KumiryoConfiguration.Create(Preview(), template), check, "未作决定前拒绝创建新应用请求");
        Reject(() => KumiryoConfiguration.ConfirmCurrentDns(pending.Id, pending.Updated.AddSeconds(-1)), check,
            "过期确认不能解锁待核对记录");
        int stops = fake.Stops;
        try { await runner.Recover(pending.Id); throw new Exception("意外接受已结束的 DNS 操作"); }
        catch (InvalidOperationException) { check(fake.Stops == stops && KeepsB(), "中断恢复入口不会回写待核对的 DNS"); }
        var bytes = File.ReadAllBytes(target.Preferences);
        string backup = Path.Combine(KumiryoConfiguration.JobFolder(pending.Id), "before.dpapi");
        var originalBackup = File.ReadAllBytes(backup);
        KumiryoConfiguration.ConfirmCurrentDns(pending.Id, pending.Updated);
        var accepted = KumiryoConfiguration.ReadReport(pending.Id)!;
        check(!accepted.BlocksNextOperation && !accepted.NeedsDnsReview && !accepted.Success && !accepted.FileComplete &&
            !accepted.RuntimeComplete && !accepted.Restored && KumiryoConfiguration.PendingOperation() is null &&
            fake.Stops == stops && bytes.SequenceEqual(File.ReadAllBytes(target.Preferences)) &&
            originalBackup.SequenceEqual(File.ReadAllBytes(backup)), "确认只记录决定，未改配置和备份，未伪造核验成功");
        Reject(() => KumiryoConfiguration.ConfirmCurrentDns(pending.Id, accepted.Updated), check, "已确认的记录不能重复确认");
        string next = Save(KumiryoConfiguration.PrepareOperation(Preview(), template));
        Reject(() => KumiryoConfiguration.ConfirmCurrentDns(next, KumiryoConfiguration.ReadReport(next)!.Updated), check,
            "普通未完成操作不能经 DNS 确认解锁");
        check(await runner.Run(next) == 0 && KeepsB(), "确认并重新预览后允许继续，保留 B");

        var second = await Drift();
        string restore = Save(KumiryoConfiguration.PrepareRestore(second.Id, false,
            t => KumiryoConfiguration.ValidateTarget(t, executable: false)));
        check(await runner.Run(restore) == 0 && KumiryoConfiguration.ReadReport(second.Id)!.Restored &&
            KumiryoConfiguration.PendingOperation() is null && KeepsB() &&
            KumiryoConfigPlan.Settings(KumiryoConfigPlan.ReadPreferences(File.ReadAllText(target.Preferences)))
                ["patchClashConfig"]!["mixed-port"]!.GetValue<int>() == 17890,
            "手动恢复仅撤回原变更，保留后来选择的 B 并解除阻塞");
    }

    public static async Task Run(string testRoot, Action<bool, string> check)
    {
        var template = KumiryoConfigPlan.Embedded("0.2.4");
        await VerifyTemplateCatalog(testRoot, check);
        VerifyCurrentVersion(check);
        var previewRoundTrip = Contract.Decode<KumiryoPreview>(Contract.Encode(new KumiryoPreview { NeedsAdministrator = true }));
        check(previewRoundTrip.NeedsAdministrator && !previewRoundTrip.CanApply, "管理员核验状态往返后仍要求授权，不误标普通预检通过");
        check(!new KumiryoOperation().AllowUiStopFallback && Contract.Decode<KumiryoOperation>(Contract.Encode(new KumiryoOperation { AllowUiStopFallback = true })).AllowUiStopFallback, "界面结束兜底默认不授权，预览授权可随操作跨进程保存");
        check(template.Settings.Count == 9 && ((JsonArray)template.Settings["globalAddedRules"]!).Count == 95, "完整 Kumiryo 模板含九个模块与 95 条规则");
        var original = Fixture(template); var originalConfig = KumiryoConfigPlan.Settings(original);
        var captured = KumiryoConfigPlan.Capture(original.ToJsonString(), "0.2.4");
        check(!Contract.Encode(captured).Contains("QA-secret") && !Contract.Encode(captured).Contains("subscription.invalid"), "模板捕获不携带登录凭据与订阅地址");
        var applied = KumiryoConfigPlan.Merge(original, template);
        check(KumiryoConfigPlan.ProtectedContentEqual(original, applied), "完整迁移保留账号、订阅、当前订阅及范围外字段");
        check(KumiryoConfigPlan.Settings(applied)["appSettingProps"]!["futureFlag"]!.GetValue<bool>(), "合并保留目标客户端新增的未知设置");
        check(KumiryoConfigPlan.Differences(KumiryoConfigPlan.Settings(applied), template).Count == 0, "迁移后的九个模块全部与模板一致");
        check(JsonNode.DeepEquals(applied, KumiryoConfigPlan.Merge(applied, template)), "重复迁移幂等且不会重复追加规则");
        var newSession = (JsonObject)applied.DeepClone(); newSession["flutter.auth_token"] = "QA-secret-new";
        var changedOutside = KumiryoConfigPlan.Settings(newSession); changedOutside["outsideModule"] = new JsonObject { ["later"] = true }; newSession["flutter.config"] = changedOutside.ToJsonString();
        var restored = KumiryoConfigPlan.RestoreBetween(newSession, original, applied);
        check(restored["flutter.auth_token"]!.GetValue<string>() == "QA-secret-new" && KumiryoConfigPlan.Settings(restored)["outsideModule"]!["later"]!.GetValue<bool>(), "恢复保留后来更新的登录状态和无关设置");
        check(KumiryoConfigPlan.Settings(restored)["patchClashConfig"]!["mixed-port"]!.GetValue<int>() == 17890, "恢复准确还原本次涉及的原设置");
        var conflict = (JsonObject)applied.DeepClone(); var conflictConfig = KumiryoConfigPlan.Settings(conflict); conflictConfig["patchClashConfig"]!["mixed-port"] = 18888; conflict["flutter.config"] = conflictConfig.ToJsonString();
        Reject(() => KumiryoConfigPlan.RestoreBetween(conflict, original, applied), check, "后续修改与恢复范围冲突时拒绝覆盖");
        check(JsonNode.DeepEquals(original, KumiryoConfigPlan.RestoreBetween(original, original, applied)), "原子写入前中断可识别原文件仍在且不重复修改");
        var unsafeTemplate = Contract.Decode<KumiryoTemplate>(Contract.Encode(template)); unsafeTemplate.Settings["patchClashConfig"]!["secret"] = "do-not-copy";
        Reject(() => KumiryoConfigPlan.Validate(unsafeTemplate), check, "拒绝含控制凭据字段的迁移模板");
        var incomplete = Contract.Decode<KumiryoTemplate>(Contract.Encode(template)); incomplete.Settings.Remove("vpnProps");
        Reject(() => KumiryoConfigPlan.Validate(incomplete), check, "缺失模块不能冒充完整迁移模板");
        string folder = Path.Combine(testRoot, "kumiryo-fixtures"); Directory.CreateDirectory(folder);
        KumiryoConfiguration.FixtureRoot.Value = Path.Combine(folder, "history");
        try
        {
            string prefsFolder = Path.Combine(folder, "client"); Directory.CreateDirectory(prefsFolder);
            var target = new KumiryoTarget { Preferences = Path.Combine(prefsFolder, "shared_preferences.json"), Executable = Path.Combine(prefsFolder, "kumiryo.exe"), Version = "0.2.4" };
            File.WriteAllText(target.Preferences, original.ToJsonString());
            string cipher = Path.Combine(folder, "backup.dpapi"); KumiryoPrivateFiles.Protect(cipher, original.ToJsonString());
            check(KumiryoPrivateFiles.Unprotect(cipher) == original.ToJsonString() && !Encoding.UTF8.GetString(File.ReadAllBytes(cipher)).Contains("QA-secret"), "DPAPI 备份可由本用户恢复且不以明文保存凭据");
            var fake = new FakeClient(target); var runner = new KumiryoJobRunner(fake, t => KumiryoConfiguration.ValidateTarget(t, false));
            string NewJob() => KumiryoConfiguration.SaveOperation(new() { Target = target, Template = template, ExpectedHash = Contract.Hash(File.ReadAllText(target.Preferences)) });
            string id = NewJob(); int exit = await runner.Run(id); var report = KumiryoConfiguration.ReadReport(id)!;
            check(exit == 0 && report.Success && report.FileComplete && report.BackupReady && report.Written && fake.Starts == 1 && fake.Stops == 1, "隔离工作流程完成退出、加密备份、写入、重开和全部模块检查");
            check(report.InitialBackupReady && KumiryoPrivateFiles.Unprotect(Path.Combine(KumiryoConfiguration.JobFolder(id), "initial.dpapi")) == original.ToJsonString(), "退出前初始原件备份读回校验并单独记录就绪状态");
            check(KumiryoConfigPlan.ProtectedContentEqual(original, KumiryoConfigPlan.ReadPreferences(File.ReadAllText(target.Preferences))), "实际文件写入后凭据与订阅保持不变");
            check(!Contract.Encode(report).Contains("QA-secret") && !Contract.Encode(report).Contains("subscription.invalid"), "可导出操作日志不包含凭据或订阅原文");
            bool repeatRejected = false; try { await runner.Run(id); } catch (InvalidOperationException) { repeatRejected = true; }
            check(repeatRejected, "同一操作编号不能重复执行");
            string restoreId = KumiryoConfiguration.SaveOperation(new() { Kind = "restore", RestoreId = id, Target = target, Template = template, ExpectedHash = Contract.Hash(File.ReadAllText(target.Preferences)) });
            check(await runner.Run(restoreId) == 0 && JsonNode.DeepEquals(original, KumiryoConfigPlan.ReadPreferences(File.ReadAllText(target.Preferences))), "实际恢复事务可还原原设置并留下自身备份");
            File.WriteAllText(target.Preferences, original.ToJsonString());
            string stale = NewJob(); File.AppendAllText(target.Preferences, " "); int stops = fake.Stops;
            check(await runner.Run(stale) == 1 && fake.Stops == stops && !KumiryoConfiguration.ReadReport(stale)!.Written, "预览后文件变化时在退出客户端前拒绝写入");
            File.WriteAllText(target.Preferences, original.ToJsonString()); fake.RefuseStop = true; string refused = NewJob();
            check(await runner.Run(refused) == 1 && JsonNode.DeepEquals(original, KumiryoConfigPlan.ReadPreferences(File.ReadAllText(target.Preferences))) && !KumiryoConfiguration.ReadReport(refused)!.Written, "客户端拒绝退出时保留原文件并给出失败记录");
            var refusedReport = KumiryoConfiguration.ReadReport(refused)!;
            check(refusedReport.InitialBackupReady && !refusedReport.BackupReady && !refusedReport.WriteStarted && !refusedReport.NeedsAdministrator, "退出失败仍保留已校验初始备份，不误报写入恢复备份或权限不足");
            fake.RefuseStop = false; fake.FailNextStart = true; File.WriteAllText(target.Preferences, original.ToJsonString()); string failed = NewJob();
            check(await runner.Run(failed) == 1 && KumiryoConfiguration.ReadReport(failed)!.Restored && JsonNode.DeepEquals(original, KumiryoConfigPlan.ReadPreferences(File.ReadAllText(target.Preferences))), "重新打开失败时自动恢复本次原设置");
            File.WriteAllText(target.Preferences, original.ToJsonString()); fake.OverwriteAtNextStart = true; string overwritten = NewJob();
            check(await runner.Run(overwritten) == 1 && !KumiryoConfiguration.ReadReport(overwritten)!.Restored && KumiryoConfiguration.ReadReport(overwritten)!.Events.Any(x => x.Phase == "恢复未完成"), "客户端覆盖配置后不盲目强写恢复并保留失败明细");
            File.WriteAllText(target.Preferences, original.ToJsonString()); string interrupted = NewJob();
            string jobFolder = KumiryoConfiguration.JobFolder(interrupted);
            KumiryoPrivateFiles.Protect(Path.Combine(jobFolder, "before.dpapi"), original.ToJsonString()); KumiryoPrivateFiles.Protect(Path.Combine(jobFolder, "after.dpapi"), applied.ToJsonString());
            var interruptedReport = KumiryoConfiguration.ReadReport(interrupted)!; interruptedReport.BackupReady = interruptedReport.WriteStarted = true; interruptedReport.ClientWasRunning = true; KumiryoConfiguration.Save(interruptedReport);
            File.WriteAllText(target.Preferences, applied.ToJsonString());
            check(await runner.Recover(interrupted) == 0 && KumiryoConfiguration.ReadReport(interrupted)!.Restored && JsonNode.DeepEquals(original, KumiryoConfigPlan.ReadPreferences(File.ReadAllText(target.Preferences))), "写入完成但完成标记丢失时可依据日志和加密副本恢复");
        }
        finally
        {
            KumiryoConfiguration.FixtureRoot.Value = null;
            string full = Path.GetFullPath(folder), boundary = Path.GetFullPath(testRoot) + Path.DirectorySeparatorChar;
            if (!full.StartsWith(boundary, StringComparison.OrdinalIgnoreCase)) throw new InvalidOperationException("测试清理边界无效。");
            if (Directory.Exists(full)) Directory.Delete(full, true);
        }
    }
    public static async Task RunTemplateCatalogOnly(string testRoot, Action<bool, string> check)
    {
        await VerifyTemplateCatalog(testRoot, check);
        VerifyCurrentVersion(check);
        KumiryoConfiguration.FixtureRoot.Value = Path.Combine(testRoot, "saved-template-preferences");
        try
        {
            var embedded = KumiryoConfigPlan.Embedded("0.2.4");
            KumiryoConfiguration.SaveTemplate(embedded);
            check(KumiryoConfiguration.SavedTemplate("0.2.4")?.SourceVersion == "0.2.4",
                "本机自定义模板独立于官方目录缓存保存并保持用户优先级");
            KumiryoConfiguration.ClearSavedTemplate();
            check(KumiryoConfiguration.SavedTemplate("0.2.4") is null,
                "切回内置/官方模板时仅清除本机自定义覆盖文件");
        }
        finally
        {
            KumiryoConfiguration.FixtureRoot.Value = null;
        }
    }
    private static void VerifyCurrentVersion(Action<bool, string> check)
    {
        var template = KumiryoConfigPlan.Embedded("0.2.5");
        var preferences = Fixture(template);
        var config = KumiryoConfigPlan.Settings(preferences);
        var network = (JsonObject)config["networkProps"]!;
        network["desktopBypassPrivateRoute"] = false;
        network["desktopBypassPrivateRouteAddress"] = new JsonArray("192.0.2.0/24");
        config["globalAddedRules"] = new JsonArray(new JsonObject { ["value"] = "DOMAIN,fixture.invalid,DIRECT" });
        var dns = (JsonObject)config["patchClashConfig"]!["dns"]!;
        foreach (string key in KumiryoConfigPlan.DnsSelectionKeys)
            dns[key] = new JsonArray("192.0.2.53");
        preferences["flutter.config"] = config.ToJsonString();
        var merged = KumiryoConfigPlan.Settings(KumiryoConfigPlan.Merge(preferences, template));
        check(template.SourceVersion == "0.2.5" && !((JsonObject)merged["networkProps"]!).ContainsKey("autoSetSystemDns"),
            "0.2.5 内置模板不写回已删除的系统 DNS 字段");
        check(JsonNode.DeepEquals(network["desktopBypassPrivateRoute"], merged["networkProps"]!["desktopBypassPrivateRoute"]) &&
            JsonNode.DeepEquals(network["desktopBypassPrivateRouteAddress"], merged["networkProps"]!["desktopBypassPrivateRouteAddress"]) &&
            JsonNode.DeepEquals(config["globalAddedRules"], merged["globalAddedRules"]),
            "0.2.5 内置模板保留目标的 TUN 绕过和非空附加规则");
        check(KumiryoConfigPlan.DnsSelectionKeys.All(key => JsonNode.DeepEquals(dns[key], merged["patchClashConfig"]!["dns"]![key])),
            "0.2.5 保留 Kumiryo 一键优选写入的三组 DNS");
        var captured = KumiryoConfigPlan.Capture(preferences.ToJsonString(), "0.2.5");
        check(JsonNode.DeepEquals(network, captured.Settings["networkProps"]) &&
            KumiryoConfigPlan.Differences(config, captured).Count == 0,
            "0.2.5 本机模板可无损捕获并预览两项 TUN 绕过设置");
        check(KumiryoInstaller.ShouldOffer(new()) &&
            KumiryoInstaller.ShouldOffer(new() { Executable = "kumiryo.exe", Version = "0.2.4" }) &&
            !KumiryoInstaller.ShouldOffer(new() { Executable = "kumiryo.exe", Version = "0.2.5" }) &&
            !KumiryoInstaller.ShouldOffer(new() { Executable = "kumiryo.exe", Version = "0.2.6" }),
            "安装提示仅针对未安装和低于内置版本的客户端");
        VerifyVersion026(check);
        VerifyCoverageAndNullPresence(check);
    }
    private static void VerifyCoverageAndNullPresence(Action<bool, string> check)
    {
        var template = KumiryoConfigPlan.Embedded("0.2.6");
        var preferences = Fixture(template);
        var config = KumiryoConfigPlan.Settings(preferences);
        config["appSettingProps"]!["futureGroup"] = new JsonObject
        {
            ["flag"] = true,
            ["nested"] = new JsonObject { ["value"] = "local" },
            ["items"] = new JsonArray("one", "two")
        };
        config["networkProps"]!["futureFlag"] = false;
        config["patchClashConfig"]!["dns"]!["futureNull"] = null;
        preferences["flutter.config"] = config.ToJsonString();
        var mergedRoot = KumiryoConfigPlan.Merge(preferences, template);
        var merged = KumiryoConfigPlan.Settings(mergedRoot);
        int unmanagedCount = KumiryoConfigPlan.UnmanagedTargetFieldCount(config, template);
        check(unmanagedCount == 6, $"模板未管理模块字段按叶项计数（{unmanagedCount}）");
        check(JsonNode.DeepEquals(config["appSettingProps"]!["futureGroup"], merged["appSettingProps"]!["futureGroup"]),
            "合并保留模板外的嵌套对象字段");
        check(JsonNode.DeepEquals(config["networkProps"]!["futureFlag"], merged["networkProps"]!["futureFlag"]),
            "合并保留模板外的模块字段");
        check(merged["patchClashConfig"]!["dns"]!.AsObject().ContainsKey("futureNull") &&
            merged["patchClashConfig"]!["dns"]!["futureNull"] is null,
            "合并保留模板外的显式 null 字段");
        check(KumiryoConfigPlan.ProtectedContentEqual(preferences, mergedRoot),
            "配置合并保留模块外账号、订阅与插件内容");

        var policyTemplate = KumiryoConfigPlan.Embedded("0.2.6");
        policyTemplate.PreserveExistingRules = policyTemplate.PreserveDnsSelection = true;
        var policyPreferences = Fixture(policyTemplate);
        var policyConfig = KumiryoConfigPlan.Settings(policyPreferences);
        policyConfig["globalAddedRules"] = new JsonArray(new JsonObject { ["value"] = "DOMAIN,fixture.invalid,DIRECT" });
        var policyDns = (JsonObject)policyConfig["patchClashConfig"]!["dns"]!;
        foreach (string key in KumiryoConfigPlan.DnsSelectionKeys) policyDns[key] = new JsonArray("192.0.2.53");
        check(KumiryoConfigPlan.PolicyPreservedArrayCount(policyConfig, policyTemplate) == 4,
            "预览单独统计由规则与三组 DNS 保留策略跳过的本机数组");

        var arrayTemplate = KumiryoConfigPlan.Embedded("0.2.6");
        var arrayPreferences = Fixture(arrayTemplate);
        var arrayConfig = KumiryoConfigPlan.Settings(arrayPreferences);
        arrayConfig["networkProps"]!["bypassDomain"] = new JsonArray("local.example");
        arrayTemplate.Settings["networkProps"]!["bypassDomain"] = new JsonArray("template.example");
        var sameCountDifference = KumiryoConfigPlan.Differences(arrayConfig, arrayTemplate)
            .Single(x => x.Path == "/networkProps/bypassDomain");
        check(sameCountDifference.Before == "列表（1 项）" && sameCountDifference.After == "列表（1 项；元素内容不同）",
            "同长度但元素不同的数组在预览中明确显示内容变化");

        var nullTemplate = KumiryoConfigPlan.Embedded("0.2.6");
        var nullPreferences = Fixture(nullTemplate);
        var nullConfig = KumiryoConfigPlan.Settings(nullPreferences);
        nullTemplate.Settings["appSettingProps"]!["optionalNull"] = null;
        nullTemplate.Settings["patchClashConfig"]!["dns"]!["nestedOptionalNull"] = null;
        var nullDifferences = KumiryoConfigPlan.Differences(nullConfig, nullTemplate);
        var appNullDifference = nullDifferences.Single(x => x.Path == "/appSettingProps/optionalNull");
        var dnsNullDifference = nullDifferences.Single(x => x.Path == "/patchClashConfig/dns/nestedOptionalNull");
        var nullMergedRoot = KumiryoConfigPlan.Merge(nullPreferences, nullTemplate);
        var nullMerged = KumiryoConfigPlan.Settings(nullMergedRoot);
        check(appNullDifference.Before == "未设置" && appNullDifference.After == "显式空值" &&
            dnsNullDifference.Before == "未设置" && dnsNullDifference.After == "显式空值" &&
            nullDifferences.Count > 0 &&
            nullMerged["appSettingProps"]!.AsObject().ContainsKey("optionalNull") && nullMerged["appSettingProps"]!["optionalNull"] is null &&
            nullMerged["patchClashConfig"]!["dns"]!.AsObject().ContainsKey("nestedOptionalNull") && nullMerged["patchClashConfig"]!["dns"]!["nestedOptionalNull"] is null &&
            KumiryoConfigPlan.ProtectedContentEqual(nullPreferences, nullMergedRoot),
            "缺失字段到显式 null 的根与嵌套写入均列入预览并保持保护内容");
        var driftedNullRoot = (JsonObject)nullMergedRoot.DeepClone();
        var driftedNullConfig = KumiryoConfigPlan.Settings(driftedNullRoot);
        driftedNullConfig["appSettingProps"]!.AsObject().Remove("optionalNull");
        driftedNullRoot["flutter.config"] = driftedNullConfig.ToJsonString();
        Reject(() => KumiryoConfigPlan.Restore(driftedNullRoot, nullPreferences, nullTemplate), check,
            "恢复检测显式 null 字段从存在变为缺失的冲突");

        var existingNullTemplate = KumiryoConfigPlan.Embedded("0.2.6");
        var existingNullPreferences = Fixture(existingNullTemplate);
        var existingNullConfig = KumiryoConfigPlan.Settings(existingNullPreferences);
        existingNullTemplate.Settings["appSettingProps"]!["explicitNull"] = null;
        existingNullConfig["appSettingProps"]!["explicitNull"] = null;
        existingNullPreferences["flutter.config"] = existingNullConfig.ToJsonString();
        var existingNullDifferences = KumiryoConfigPlan.Differences(existingNullConfig, existingNullTemplate);
        var existingNullMerged = KumiryoConfigPlan.Settings(KumiryoConfigPlan.Merge(existingNullPreferences, existingNullTemplate));
        check(existingNullDifferences.All(x => x.Path != "/appSettingProps/explicitNull") &&
            existingNullMerged["appSettingProps"]!.AsObject().ContainsKey("explicitNull") && existingNullMerged["appSettingProps"]!["explicitNull"] is null,
            "目标已存在的显式 null 与模板显式 null 相同，预览不误报且合并保留其存在状态");
        existingNullTemplate.Settings["appSettingProps"]!["explicitNull"] = false;
        var nullToValue = KumiryoConfigPlan.Differences(existingNullConfig, existingNullTemplate)
            .Single(x => x.Path == "/appSettingProps/explicitNull");
        check(nullToValue.Before == "显式空值" && nullToValue.After == "关闭",
            "已有显式 null 被模板非空值替换时，预览明确保留原字段存在语义");
    }
    private static async Task VerifyTemplateCatalog(string testRoot, Action<bool, string> check)
    {
        using var signingKey = ECDsa.Create(ECCurve.NamedCurves.nistP256);
        string publicKey = Convert.ToBase64String(signingKey.ExportSubjectPublicKeyInfo());
        var template = KumiryoConfigPlan.Embedded("0.2.6");
        byte[] templateBytes = JsonSerializer.SerializeToUtf8Bytes(template, Contract.Json);
        string templateHash = Convert.ToHexString(SHA256.HashData(templateBytes)).ToLowerInvariant();
        var current = SignCatalog(signingKey, 2, templateHash);
        var stale = SignCatalog(signingKey, 1, templateHash);
        var firstMirror = new Uri("https://raw.githubusercontent.com/lizhengyi3003/FeiChuan-Toolbox-Kumiryo-Templates/test-mirror/");
        var secondMirror = new Uri("https://cdn.jsdelivr.net/gh/lizhengyi3003/FeiChuan-Toolbox-Kumiryo-Templates@test-mirror/");
        string cacheRoot = Path.Combine(testRoot, "kumiryo-catalog-cache");

        var initialResponses = new Dictionary<string, byte[]>(StringComparer.Ordinal)
        {
            [new Uri(firstMirror, "catalog.json").AbsoluteUri] = current.Catalog,
            [new Uri(firstMirror, "catalog.json.sig").AbsoluteUri] = [0],
            [new Uri(secondMirror, "catalog.json").AbsoluteUri] = current.Catalog,
            [new Uri(secondMirror, "catalog.json.sig").AbsoluteUri] = current.Signature,
            [new Uri(secondMirror, "templates/kumiryo/0.2.6.json").AbsoluteUri] = templateBytes
        };
        var initialHandler = new TemplateCatalogHandler(initialResponses);
        using (var client = new HttpClient(initialHandler))
        {
            var catalog = new KumiryoTemplateCatalog(client, cacheRoot, [firstMirror, secondMirror], publicKey);
            var result = await catalog.ResolveAsync("0.2.6");
            check(result.Sequence == 2 && result.Source == "cdn.jsdelivr.net" && !result.FromCache &&
                KumiryoConfigPlan.TemplateHash(result.Template) == KumiryoConfigPlan.TemplateHash(template) &&
                initialHandler.RequestedUris.Contains(new Uri(firstMirror, "catalog.json.sig").AbsoluteUri),
                "模板目录在首个镜像签名错误时切换到备用镜像并使用注入的验证公钥");
        }

        var redirectResponses = new Dictionary<string, byte[]>(StringComparer.Ordinal)
        {
            [new Uri(secondMirror, "catalog.json").AbsoluteUri] = current.Catalog,
            [new Uri(secondMirror, "catalog.json.sig").AbsoluteUri] = current.Signature
        };
        var redirectHandler = new TemplateCatalogHandler(
            redirectResponses,
            new Dictionary<string, string>(StringComparer.Ordinal)
            {
                [new Uri(firstMirror, "catalog.json").AbsoluteUri] = "https://untrusted.example/catalog.json"
            });
        using (var client = new HttpClient(redirectHandler))
        {
            var catalog = new KumiryoTemplateCatalog(client, cacheRoot, [firstMirror, secondMirror], publicKey);
            var result = await catalog.ResolveAsync("0.2.6");
            check(result.Sequence == 2 && result.FromCache &&
                !redirectHandler.RequestedUris.Any(uri => uri.Contains("untrusted.example", StringComparison.Ordinal)),
                "模板目录拒绝非允许主机的重定向且不会向目标地址发送请求");
        }

        var offlineHandler = new TemplateCatalogHandler(new Dictionary<string, byte[]>(StringComparer.Ordinal));
        using (var client = new HttpClient(offlineHandler))
        {
            var catalog = new KumiryoTemplateCatalog(client, cacheRoot, [firstMirror, secondMirror], publicKey);
            var result = await catalog.ResolveAsync("0.2.6", offline: true);
            check(result.Sequence == 2 && result.FromCache && result.Source == "verified-cache" && offlineHandler.RequestedUris.Count == 0,
                "模板目录无网络时从本机已签名缓存读取且不发起网络请求");
        }

        var replayResponses = new Dictionary<string, byte[]>(StringComparer.Ordinal)
        {
            [new Uri(firstMirror, "catalog.json").AbsoluteUri] = stale.Catalog,
            [new Uri(firstMirror, "catalog.json.sig").AbsoluteUri] = stale.Signature,
            [new Uri(secondMirror, "catalog.json").AbsoluteUri] = current.Catalog,
            [new Uri(secondMirror, "catalog.json.sig").AbsoluteUri] = current.Signature
        };
        var replayHandler = new TemplateCatalogHandler(replayResponses);
        using (var client = new HttpClient(replayHandler))
        {
            var catalog = new KumiryoTemplateCatalog(client, cacheRoot, [firstMirror, secondMirror], publicKey);
            var result = await catalog.ResolveAsync("0.2.6");
            check(result.Sequence == 2 && result.FromCache && replayHandler.RequestedUris.Contains(new Uri(firstMirror, "catalog.json").AbsoluteUri),
                "模板目录拒绝较旧的有效签名版本并保留本机较新目录");
        }

        string cachedTemplate = Path.Combine(cacheRoot, current.Hash, "templates", "0.2.6.json");
        File.WriteAllText(cachedTemplate, "{}");
        bool corruptedCacheRejected = false;
        try
        {
            using var client = new HttpClient(new TemplateCatalogHandler(new Dictionary<string, byte[]>(StringComparer.Ordinal)));
            var catalog = new KumiryoTemplateCatalog(client, cacheRoot, [firstMirror, secondMirror], publicKey);
            await catalog.ResolveAsync("0.2.6", offline: true);
        }
        catch (IOException)
        {
            corruptedCacheRejected = true;
        }
        check(corruptedCacheRejected, "模板缓存内容被改动后离线读取拒绝使用损坏文件");

        (byte[] Catalog, byte[] Signature, string Hash) SignCatalog(ECDsa key, long sequence, string assetHash)
        {
            var manifest = new JsonObject
            {
                ["catalogSchema"] = 1,
                ["channel"] = "stable",
                ["sequence"] = sequence,
                ["publishedAtUtc"] = DateTimeOffset.UtcNow.ToString("O"),
                ["sourceCommit"] = new string('a', 40),
                ["minimumToolboxVersion"] = Contract.ProductVersion,
                ["templates"] = new JsonArray(new JsonObject
                {
                    ["clientVersion"] = "0.2.6",
                    ["templateSchema"] = 1,
                    ["sha256"] = assetHash,
                    ["file"] = "templates/kumiryo/0.2.6.json"
                })
            };
            byte[] catalogBytes = Encoding.UTF8.GetBytes(manifest.ToJsonString(Contract.Json));
            byte[] signature = key.SignData(catalogBytes, HashAlgorithmName.SHA256);
            return (catalogBytes, Encoding.UTF8.GetBytes(Convert.ToBase64String(signature)),
                Convert.ToHexString(SHA256.HashData(catalogBytes)).ToLowerInvariant());
        }
    }
    private static void VerifyVersion026(Action<bool, string> check)
    {
        var template = KumiryoConfigPlan.Embedded("0.2.6");
        var preferences = Fixture(template);
        var config = KumiryoConfigPlan.Settings(preferences);
        var appSettings = (JsonObject)config["appSettingProps"]!;
        appSettings["homeServiceCheckEnabled"] = false;
        var network = (JsonObject)config["networkProps"]!;
        network["desktopBypassPrivateRoute"] = true;
        network["desktopBypassPrivateRouteAddress"] = new JsonArray("192.0.2.0/24", "198.51.100.0/24");
        config["globalAddedRules"] = new JsonArray(new JsonObject { ["value"] = "DOMAIN,fixture.invalid,DIRECT" });
        preferences["flutter.config"] = config.ToJsonString();

        var merged = KumiryoConfigPlan.Settings(KumiryoConfigPlan.Merge(preferences, template));
        var captured = KumiryoConfigPlan.Capture(preferences.ToJsonString(), "0.2.6");
        var previousTemplate = KumiryoConfigPlan.Embedded("0.2.5");
        var upgraded = KumiryoConfigPlan.ForTargetVersion(previousTemplate, "0.2.6");
        check(template.SourceVersion == "0.2.6" &&
            !template.Settings["networkProps"]!.AsObject().ContainsKey("autoSetSystemDns") &&
            !template.Settings["proxiesStyleProps"]!.AsObject().ContainsKey("iconStyle") &&
            !template.Settings["proxiesStyleProps"]!.AsObject().ContainsKey("type"),
            "0.2.6 内置模板使用新版字段集");
        check(JsonNode.DeepEquals(appSettings["homeServiceCheckEnabled"], merged["appSettingProps"]!["homeServiceCheckEnabled"]) &&
            JsonNode.DeepEquals(network["desktopBypassPrivateRoute"], merged["networkProps"]!["desktopBypassPrivateRoute"]) &&
            JsonNode.DeepEquals(network["desktopBypassPrivateRouteAddress"], merged["networkProps"]!["desktopBypassPrivateRouteAddress"]),
            "0.2.6 合并保留首页检查和 TUN 绕过设置");
        check(!captured.Settings["networkProps"]!.AsObject().ContainsKey("autoSetSystemDns") &&
            !captured.Settings["proxiesStyleProps"]!.AsObject().ContainsKey("iconStyle") &&
            !captured.Settings["proxiesStyleProps"]!.AsObject().ContainsKey("type") &&
            KumiryoConfigPlan.Differences(config, captured).Count == 0,
            "0.2.6 本机模板不捕获已移除字段且预览无差异");
        check(upgraded.SourceVersion == "0.2.6" &&
            !upgraded.Settings["proxiesStyleProps"]!.AsObject().ContainsKey("iconStyle") &&
            !upgraded.Settings["proxiesStyleProps"]!.AsObject().ContainsKey("type"),
            "已保存的 0.2.5 模板可安全适配 0.2.6");
        var invalid = KumiryoConfigPlan.Embedded("0.2.6");
        invalid.Settings["appSettingProps"]!["homeServiceCheckEnabled"] = "false";
        Reject(() => KumiryoConfigPlan.Validate(invalid), check, "0.2.6 拒绝错误类型的首页检查开关");
    }
    private static void Reject(Action run, Action<bool, string> check, string message)
    { try { run(); } catch (Exception ex) when (ex is InvalidDataException or InvalidOperationException) { check(true, message); return; } throw new Exception("未拒绝：" + message); }
    private static JsonObject Fixture(KumiryoTemplate template)
    {
        var config = (JsonObject)template.Settings.DeepClone(); config["profiles"] = new JsonArray(new JsonObject { ["url"] = "https://subscription.invalid/?token=QA-secret" }); config["currentProfileId"] = 773;
        config["outsideModule"] = new JsonObject { ["preserve"] = true }; config["appSettingProps"]!["futureFlag"] = true;
        config["globalAddedRules"] = new JsonArray(); config["overrideDns"] = false; config["patchClashConfig"]!["mixed-port"] = 17890;
        return new JsonObject { ["flutter.config"] = config.ToJsonString(), ["flutter.auth_token"] = "QA-secret", ["flutter.version"] = 1, ["other.plugin"] = new JsonObject { ["preserve"] = true } };
    }
    private sealed class FakeClient(KumiryoTarget target) : IKumiryoClient
    {
        public int Starts, Stops; public bool RefuseStop, FailNextStart, OverwriteAtNextStart, ChangeDnsAtNextStart;
        private bool _running = true;
        public bool Running(KumiryoTarget t) => _running;
        public bool Connected(KumiryoTarget t) => false;
        public Task Stop(KumiryoTarget t) { Stops++; if (RefuseStop) throw new InvalidOperationException("模拟拒绝退出"); _running = false; return Task.CompletedTask; }
        public Task Start(KumiryoTarget t)
        {
            Starts++; if (FailNextStart) { FailNextStart = false; throw new IOException("fixture start failure"); }
            _running = true;
            if (ChangeDnsAtNextStart)
            {
                ChangeDnsAtNextStart = false;
                var root = KumiryoConfigPlan.ReadPreferences(File.ReadAllText(target.Preferences));
                var config = KumiryoConfigPlan.Settings(root);
                config["patchClashConfig"]!["dns"]!["nameserver"] = new JsonArray("192.0.2.20");
                root["flutter.config"] = config.ToJsonString();
                File.WriteAllText(target.Preferences, root.ToJsonString());
            }
            if (OverwriteAtNextStart)
            {
                OverwriteAtNextStart = false; var root = KumiryoConfigPlan.ReadPreferences(File.ReadAllText(target.Preferences)); var config = KumiryoConfigPlan.Settings(root); config["patchClashConfig"]!["mixed-port"] = 18888; root["flutter.config"] = config.ToJsonString(); File.WriteAllText(target.Preferences, root.ToJsonString());
            }
            return Task.CompletedTask;
        }
        public List<KumiryoCheck> Runtime(KumiryoTarget t, KumiryoTemplate template) => [new("隔离模拟运行", "通过", "不操作真实进程、服务或网络。")];
    }
    private sealed class TemplateCatalogHandler(
        IReadOnlyDictionary<string, byte[]> responses,
        IReadOnlyDictionary<string, string>? redirects = null) : HttpMessageHandler
    {
        public List<string> RequestedUris { get; } = [];

        protected override Task<HttpResponseMessage> SendAsync(HttpRequestMessage request, CancellationToken cancellationToken)
        {
            string uri = request.RequestUri!.AbsoluteUri;
            RequestedUris.Add(uri);
            if (redirects is not null && redirects.TryGetValue(uri, out string? destination))
            {
                var redirect = new HttpResponseMessage(HttpStatusCode.TemporaryRedirect)
                {
                    RequestMessage = request
                };
                redirect.Headers.Location = new Uri(destination);
                return Task.FromResult(redirect);
            }
            if (!responses.TryGetValue(uri, out byte[]? content))
            {
                return Task.FromResult(new HttpResponseMessage(HttpStatusCode.ServiceUnavailable)
                {
                    RequestMessage = request
                });
            }

            var response = new HttpResponseMessage(HttpStatusCode.OK)
            {
                Content = new ByteArrayContent(content),
                RequestMessage = request
            };
            return Task.FromResult(response);
        }
    }
}
