using System.Net;
using System.Security.Cryptography;
using System.Text;
using System.Text.Json.Nodes;
using TunHotspot.Core;

internal static class KumiryoTemplateStatusTests
{
    public static async Task Run(string root, Action<bool, string> check)
    {
        var now = DateTimeOffset.UtcNow;
        string hash = new('a', 64);
        var selected = new KumiryoTemplateSelection(KumiryoTemplateOrigin.VerifiedCache, "0.2.6", 3, hash);
        var latest = new KumiryoOnlineCatalog(3, hash, "0.2.6", now, "fixture.invalid");
        var success = new KumiryoOnlineCheck(KumiryoOnlineCheckState.Succeeded, now, latest);
        check(KumiryoTemplateStatus.Freshness(selected, success, now).ConfirmedCurrent,
            "新近在线成功且所选目录身份一致时才确认检查时刻最新");
        foreach (var state in new[] { KumiryoOnlineCheckState.NotChecked, KumiryoOnlineCheckState.Checking,
                     KumiryoOnlineCheckState.Failed, KumiryoOnlineCheckState.Offline })
        {
            var status = KumiryoTemplateStatus.Freshness(selected, success with { State = state }, now);
            check(!status.ConfirmedCurrent && status.Detail.Contains("最近成功"),
                $"{state} 保留成功历史但不冒充本次联网成功");
        }
        check(!KumiryoTemplateStatus.Freshness(selected, success, now.AddDays(2)).ConfirmedCurrent &&
            !KumiryoTemplateStatus.Freshness(selected, success, now.AddMinutes(-1)).ConfirmedCurrent,
            "过期或时钟倒退的在线检查不能绿标最新");
        check(!KumiryoTemplateStatus.Freshness(selected with { Origin = KumiryoTemplateOrigin.Local }, success, now).ConfirmedCurrent &&
            !KumiryoTemplateStatus.Freshness(selected with { Origin = KumiryoTemplateOrigin.Bundled }, success, now).ConfirmedCurrent,
            "本机与随包模板来源独立，不能因线上成功而变成最新官方模板");
        foreach (var other in new[] { selected with { Sequence = 2 }, selected with { CatalogHash = new string('b', 64) },
                     selected with { ClientVersion = "0.2.5" } })
            check(!KumiryoTemplateStatus.Freshness(other, success, now).ConfirmedCurrent,
                "序号、摘要及目标版本分别参与所选模板身份比较");
        check(selected.DisplayName.StartsWith("官方模板缓存") &&
            (selected with { Origin = KumiryoTemplateOrigin.OfficialOnline }).DisplayName.StartsWith("官方线上模板"),
            "线上主显示名按真实来源生成，不继承 payload 内置名称");

        var template = KumiryoConfigPlan.Embedded("0.2.6");
        var config = (JsonObject)template.Settings.DeepClone();
        config["globalAddedRules"] = new JsonArray(new JsonObject { ["value"] = "DOMAIN,fixture.invalid,DIRECT" });
        config["patchClashConfig"]!["dns"]!["nameserver"] = new JsonArray("192.0.2.53");
        var differences = KumiryoConfigPlan.Differences(config, template);
        var preview = new KumiryoPreview { Differences = differences };
        check(differences.Count == 0 && KumiryoTemplateStatus.SettingsTitle(preview) == "模板声明字段与持久设置一致" &&
            KumiryoTemplateStatus.SettingsBoundary.Contains("不代表曾执行应用") &&
            KumiryoTemplateStatus.SettingsBoundary.Contains("不代表运行核心已经核验") &&
            KumiryoTemplateStatus.SettingsBoundary.Contains("未由模板管理的目标字段会保留") &&
            KumiryoTemplateStatus.SettingsBoundary.Contains("数组按整表替换"),
            "按保留策略一致但从未应用时不伪造应用/运行核验状态");
        check(KumiryoTemplateStatus.SettingsTitle(new() { NeedsAdministrator = true }).Contains("尚待") &&
            KumiryoTemplateStatus.SettingsTitle(new() { Blocks = ["fixture"] }).Contains("未完成"),
            "权限或预检失败不会把空差集误报设置一致");
        var checks = KumiryoConfigPlan.Modules.Select((m, i) => new KumiryoCheck(m.Name,
            i == 6 ? "失败" : i == 3 ? "待配置" : "通过", "合成验证")).ToList();
        var ordered = KumiryoTemplateStatus.OrderChecks(checks);
        check(ordered.Count == 9 && ordered[0] == checks[6] && ordered[1] == checks[3] &&
            ordered.Skip(2).SequenceEqual(checks.Where(c => c.State == "通过")),
            "九模块失败与待处理优先，同级保留稳定顺序");

        await VerifyResolver(Path.Combine(root, "template-status"), check);
    }

    private static async Task VerifyResolver(string root, Action<bool, string> check)
    {
        using var key = ECDsa.Create(ECCurve.NamedCurves.nistP256);
        string publicKey = Convert.ToBase64String(key.ExportSubjectPublicKeyInfo());
        var template = KumiryoConfigPlan.Embedded("0.2.6");
        byte[] asset = Encoding.UTF8.GetBytes(Contract.Encode(template));
        string assetHash = Convert.ToHexString(SHA256.HashData(asset)).ToLowerInvariant();
        var published = DateTimeOffset.UtcNow.AddDays(-4);
        var manifest = new JsonObject
        {
            ["catalogSchema"] = 1, ["channel"] = "stable", ["sequence"] = 3,
            ["publishedAtUtc"] = published.ToString("O"), ["sourceCommit"] = new string('c', 40),
            ["minimumToolboxVersion"] = Contract.ProductVersion,
            ["templates"] = new JsonArray(new JsonObject { ["clientVersion"] = "0.2.6", ["templateSchema"] = 1,
                ["sha256"] = assetHash, ["file"] = "templates/kumiryo/0.2.6.json" })
        };
        byte[] catalogBytes = Encoding.UTF8.GetBytes(manifest.ToJsonString());
        byte[] signature = Encoding.UTF8.GetBytes(Convert.ToBase64String(key.SignData(catalogBytes, HashAlgorithmName.SHA256)));
        var handler = new Handler(new() { ["catalog.json"] = catalogBytes, ["catalog.json.sig"] = signature,
            ["templates/kumiryo/0.2.6.json"] = asset });
        using var client = new HttpClient(handler);
        var mirrors = new[] { new Uri("https://raw.githubusercontent.com/fixture/") };
        var catalog = new KumiryoTemplateCatalog(client, root, mirrors, publicKey);
        var first = await catalog.ResolveAsync("0.2.6");
        check(!first.FromCache && catalog.CheckStatus.State == KumiryoOnlineCheckState.Succeeded &&
            first.LastSuccessfulOnlineCheck is not null && first.PublishedAtUtc == published &&
            first.LastSuccessfulOnlineCheck.CheckedAtUtc > published,
            "真实解析器分别记录已签名发布时间与实际在线检查时间");
        var second = await catalog.ResolveAsync("0.2.6");
        check(second.FromCache && catalog.CheckStatus.State == KumiryoOnlineCheckState.Succeeded &&
            second.LastSuccessfulOnlineCheck!.CheckedAtUtc >= first.LastSuccessfulOnlineCheck!.CheckedAtUtc,
            "在线重验目录后命中缓存仍是本次在线成功，缓存来源与检查结果分开");
        var lastSuccess = catalog.CheckStatus.LastSuccess;
        check(JsonNode.Parse(File.ReadAllText(Path.Combine(root, "current.json")))!.AsObject().Count == 2,
            "成功检查历史独立保存，不扩展旧版严格解码的缓存指针协议");
        handler.Fail = true;
        var fallback = await catalog.ResolveAsync("0.2.6");
        check(fallback.FromCache && catalog.CheckStatus.State == KumiryoOnlineCheckState.Failed &&
            catalog.CheckStatus.LastSuccess == lastSuccess,
            "在线失败回退已签名缓存，保留上次成功历史且不伪造当前成功");
        int requests = handler.Requests;
        var restarted = new KumiryoTemplateCatalog(client, root, mirrors, publicKey);
        await restarted.ResolveAsync("0.2.6", offline: true);
        check(handler.Requests == requests && restarted.CheckStatus.State == KumiryoOnlineCheckState.Offline &&
            restarted.CheckStatus.LastSuccess?.CheckedAtUtc == lastSuccess?.CheckedAtUtc,
            "重新打开后离线只读真实成功记录，不用缓存写入时间冒充联网时间");
        var pointerJson = File.ReadAllText(Path.Combine(root, "current.json"));
        var strictLegacy = Contract.Decode<LegacyPointer>(pointerJson);
        check(strictLegacy.Sequence == 3 && strictLegacy.CatalogHash == lastSuccess!.CatalogHash,
            "1.6.6同款严格Contract.Json读取新版缓存指针成功");
        string historyPath = Path.Combine(root, "online-check.json");
        string genuineHistory = File.ReadAllText(historyPath);
        foreach (var forged in new[] { lastSuccess! with { Sequence = 2 }, lastSuccess! with { CatalogHash = new string('f', 64) },
                     lastSuccess! with { ClientVersion = "0.2.5" } })
        {
            File.WriteAllText(historyPath, Contract.Encode(forged));
            var mismatch = new KumiryoTemplateCatalog(client, root, mirrors, publicKey);
            await mismatch.ResolveAsync("0.2.6", offline: true);
            check(mismatch.CheckStatus.LastSuccess is null, "伪旧历史记录与已验签目录身份或目标版本不符时拒绝复用");
        }
        File.WriteAllText(historyPath, genuineHistory);
        var fakeFuture = lastSuccess! with { CheckedAtUtc = DateTimeOffset.UtcNow.AddDays(2) };
        File.WriteAllText(historyPath, Contract.Encode(fakeFuture));
        var future = new KumiryoTemplateCatalog(client, root, mirrors, publicKey);
        await future.ResolveAsync("0.2.6", offline: true);
        var futureSelection = new KumiryoTemplateSelection(KumiryoTemplateOrigin.VerifiedCache, "0.2.6", 3, fakeFuture.CatalogHash);
        check(!KumiryoTemplateStatus.Freshness(futureSelection, future.CheckStatus, DateTimeOffset.UtcNow).ConfirmedCurrent,
            "本地存在未来时间成功记录也不能把离线状态绿标最新");
        File.Delete(Path.Combine(root, "online-check.json"));
        var legacy = new KumiryoTemplateCatalog(client, root, mirrors, publicKey);
        await legacy.ResolveAsync("0.2.6", offline: true);
        check(legacy.CheckStatus.LastSuccess is null, "旧缓存缺少在线记录时不猜测成功时间");
        var unavailable = new KumiryoTemplateCatalog(client, Path.Combine(root, "missing"), mirrors, publicKey);
        try { await unavailable.ResolveAsync("0.2.6"); throw new Exception("unavailable catalog accepted"); }
        catch (IOException) { check(unavailable.CheckStatus.State == KumiryoOnlineCheckState.Failed &&
            unavailable.CheckStatus.LastSuccess is null, "无缓存的在线失败也保留明确失败状态"); }
    }

    private sealed record LegacyPointer(string CatalogHash, long Sequence);

    private sealed class Handler(Dictionary<string, byte[]> objects) : HttpMessageHandler
    {
        public bool Fail { get; set; }
        public int Requests { get; private set; }
        protected override Task<HttpResponseMessage> SendAsync(HttpRequestMessage request, CancellationToken cancellationToken)
        {
            Requests++;
            string path = request.RequestUri!.AbsolutePath["/fixture/".Length..];
            return Task.FromResult(new HttpResponseMessage(!Fail && objects.ContainsKey(path) ? HttpStatusCode.OK : HttpStatusCode.ServiceUnavailable)
            { RequestMessage = request, Content = new ByteArrayContent(!Fail && objects.TryGetValue(path, out var data) ? data : []) });
        }
    }
}
