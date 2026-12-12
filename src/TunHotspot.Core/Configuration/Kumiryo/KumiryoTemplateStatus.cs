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

    public static IReadOnlyList<KumiryoCheck> OrderChecks(IEnumerable<KumiryoCheck> checks) =>
        checks.OrderBy(check => check.State == "失败" || check.State == "不一致" ? 0 : check.State == "通过" ? 2 : 1).ToList();
}
