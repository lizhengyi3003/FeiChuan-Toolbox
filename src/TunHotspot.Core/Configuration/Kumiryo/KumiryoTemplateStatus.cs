namespace TunHotspot.Core;

public enum KumiryoTemplateOrigin { Bundled, Local, OfficialOnline, VerifiedCache }
public enum KumiryoOnlineCheckState { NotChecked, Checking, Succeeded, Failed, Offline }

public sealed record KumiryoOnlineCatalog(long Sequence, string CatalogHash, string ClientVersion,
    DateTimeOffset CheckedAtUtc, string Source);

public sealed record KumiryoOnlineCheck(KumiryoOnlineCheckState State, DateTimeOffset? AttemptedAtUtc = null,
    KumiryoOnlineCatalog? LastSuccess = null);

public sealed record KumiryoTemplateSelection(KumiryoTemplateOrigin Origin, string ClientVersion,
    long? Sequence = null, string CatalogHash = "", DateTimeOffset? PublishedAtUtc = null, string Source = "")
{
    public string DisplayName => Origin switch
    {
        KumiryoTemplateOrigin.OfficialOnline => $"官方线上模板 · Kumiryo {ClientVersion}",
        KumiryoTemplateOrigin.VerifiedCache => $"官方模板缓存 · Kumiryo {ClientVersion}",
        KumiryoTemplateOrigin.Local => $"本机自定义模板 · Kumiryo {ClientVersion}",
        _ => $"随包备用模板 · Kumiryo {ClientVersion}"
    };
}

public sealed record KumiryoTemplateFreshness(string Title, string Detail, bool ConfirmedCurrent);

public sealed record KumiryoAdministratorState(string Title, KumiryoPreview? Preview, string BlockingReasons)
{
    public static KumiryoAdministratorState Waiting => new("管理员预览尚未完成", null, "");

    public static KumiryoAdministratorState Completed(KumiryoPreview preview) =>
        KumiryoTemplateStatus.AdministratorPreviewComplete(preview)
            ? new("管理员核验已完成", preview, "")
            : new("管理员核验发现待处理项", null, preview.Blocks.Count > 0
                ? string.Join("\n", preview.Blocks) : "管理员预览未完成，请重新核验。");

    public static KumiryoAdministratorState Failed(Exception error) => error switch
    {
        System.ComponentModel.Win32Exception { NativeErrorCode: 1223 } =>
            new("管理员核验已取消", null, "Windows UAC 授权已取消，没有修改客户端配置。"),
        OperationCanceledException or TimeoutException =>
            new("管理员核验超时", null, "未在规定时间内收到核验结果，请重新预览。"),
        _ => new("管理员核验未完成", null, KumiryoConfiguration.SafeError(error))
    };
}

public static class KumiryoTemplateStatus
{
    public static readonly TimeSpan OnlineCheckLifetime = TimeSpan.FromHours(24);

    public static KumiryoTemplateFreshness Freshness(KumiryoTemplateSelection selected,
        KumiryoOnlineCheck check, DateTimeOffset now)
    {
        var last = check.LastSuccess;
        string history = last is null ? "尚无成功在线检查记录。" :
            $"最近成功：目录 {last.Sequence} · Kumiryo {last.ClientVersion} · {last.CheckedAtUtc.ToLocalTime():yyyy-MM-dd HH:mm:ss}。";
        if (check.State != KumiryoOnlineCheckState.Succeeded)
        {
            string title = check.State switch
            {
                KumiryoOnlineCheckState.Checking => "正在检查线上目录",
                KumiryoOnlineCheckState.Failed => "本次在线检查失败",
                KumiryoOnlineCheckState.Offline => "离线，未确认线上最新目录",
                _ => "尚未检查线上目录"
            };
            return new(title, history + " 仅验证缓存不能确认当前线上是否有更新。", false);
        }
        if (last is null || now < last.CheckedAtUtc || now - last.CheckedAtUtc > OnlineCheckLifetime)
            return new("在线检查已过期，请重新检查", history, false);
        bool same = (selected.Origin is KumiryoTemplateOrigin.OfficialOnline or KumiryoTemplateOrigin.VerifiedCache) &&
            selected.Sequence == last.Sequence && selected.CatalogHash == last.CatalogHash &&
            selected.ClientVersion == last.ClientVersion;
        if ((selected.Origin is KumiryoTemplateOrigin.OfficialOnline or KumiryoTemplateOrigin.VerifiedCache) &&
            selected.ClientVersion == last.ClientVersion && selected.Sequence < last.Sequence)
            return new($"有更新：目录 {last.Sequence}（当前 {selected.Sequence}）", history + " 在模板管理中选择新模板后查看预览。", false);
        return same
            ? new("已与本次在线检查的最新目录一致", history + " 此结论对应检查时刻。", true)
            : new("线上目录已检查，当前选用其他模板", history + " 当前选用模板保持独立。", false);
    }

    public static string SettingsTitle(KumiryoPreview preview) => preview.NeedsAdministrator ? "所选模板字段尚待管理员核验" :
        preview.Blocks.Count > 0 ? "模板字段预检未完成" : preview.Differences.Count == 0
            ? "模板声明字段与持久设置一致" : $"模板声明字段有 {preview.Differences.Count} 处差异";

    public const string SettingsBoundary = "按所选模板声明的字段及保留策略比较。未由模板管理的目标字段会保留；对象按字段合并，数组按整表替换，保留策略明确跳过的数组不计入差异。结果一致不代表曾执行应用，也不代表运行核心已经核验。";

    internal static bool AdministratorPreviewComplete(KumiryoPreview preview)
    {
        static bool IsHash(string value) => value.Length == 64 && value.All(char.IsAsciiHexDigit);
        if (!preview.CanApply || preview.UnmanagedTargetFieldCount is not >= 0 ||
            preview.PolicyPreservedArrayCount is not (>= 0 and <= 4) || preview.Rules < 0 ||
            !IsHash(preview.FileHash) || !IsHash(preview.TemplateHash) ||
            preview.Checks.Count != KumiryoConfigPlan.Modules.Length + 2 ||
            preview.Checks.Any(x => x is null) || preview.Checks.Select(x => x.Name).Distinct().Count() != preview.Checks.Count)
            return false;

        var paths = new HashSet<string>(StringComparer.Ordinal);
        foreach (var difference in preview.Differences)
        {
            if (difference is null || !paths.Add(difference.Path) ||
                !KumiryoConfigPlan.Modules.Any(m => difference.Path == "/" + m.Key ||
                    difference.Path.StartsWith("/" + m.Key + "/", StringComparison.Ordinal))) return false;
        }
        return preview.Checks.Any(x => x is { Name: "版本", State: "通过" }) &&
            preview.Checks.Any(x => x is { Name: "账号、订阅与登录信息", State: "通过" }) &&
            KumiryoConfiguration.ModuleChecks(preview.Differences).All(preview.Checks.Contains);
    }

    public static string AdministratorDifferences(KumiryoPreview preview) =>
        AdministratorPreviewComplete(preview)
            ? $"所选模板声明字段有 {preview.Differences.Count} 处差异。"
            : "管理员预览未完成，差异数暂不可用。";

    public static string Coverage(int? unmanaged, int? preserved) =>
        (unmanaged is int fields ? $"九个模块中有 {fields} 个本机字段未由模板管理。" : "未管理字段数待核对。") +
        (preserved is int arrays ? $"另有 {arrays} 个本机数组按策略保留。" : "按策略保留的数组数待核对。");

    public static string CheckSummary(IEnumerable<KumiryoCheck> checks)
    {
        var groups = checks.GroupBy(x => x.Name switch
        {
            "版本" or "账号、订阅与登录信息" or "权限" => "范围与版本",
            "恢复后的持久设置" or "恢复文件读回" => "恢复核验",
            "已有附加规则" => "规则保留",
            "DNS 选择保留" => "DNS 选择保留",
            _ when KumiryoConfigPlan.Modules.Any(m => m.Name == x.Name) => "所选模板声明字段",
            _ => "运行核验"
        });
        return string.Join(" · ", groups.Select(group =>
        {
            int pending = group.Count(x => x.State is not ("通过" or "不适用"));
            return group.Key == "所选模板声明字段"
                ? $"{group.Key} {group.Count(x => x.State == "通过")} / {group.Count()} 个模块通过，{pending} 个待处理"
                : $"{group.Key} {group.Count()} 项，{pending} 项待处理";
        }));
    }

    public static string RuntimeSummary(IEnumerable<KumiryoCheck> checks)
    {
        int pending = checks.Count(x => x.State is not ("通过" or "不适用"));
        return pending == 0 ? "运行核验无待处理项。" : $"运行核验有 {pending} 项待处理。";
    }

    // Cancellation of Task.Run cannot stop a synchronous read already in progress.
    public static async Task<T> ReadForPageAsync<T>(Func<T> read, CancellationToken lifetime)
    {
        var value = await Task.Run(read, lifetime);
        lifetime.ThrowIfCancellationRequested();
        return value;
    }

    public static IReadOnlyList<KumiryoCheck> OrderChecks(IEnumerable<KumiryoCheck> checks) =>
        checks.OrderBy(check => check.State is "失败" or "不一致" or "未通过" ? 0 : check.State == "通过" ? 2 : 1).ToList();
}
