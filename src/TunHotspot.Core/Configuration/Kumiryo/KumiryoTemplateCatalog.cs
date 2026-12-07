using System.Net;
using System.Net.Http.Headers;
using System.Security.Cryptography;
using System.Text;
using System.Text.Json;

namespace TunHotspot.Core;

public sealed record KumiryoTemplateCatalogResult(
    KumiryoTemplate Template,
    long Sequence,
    string CatalogHash,
    bool FromCache,
    string Source)
{
    public DateTimeOffset? PublishedAtUtc { get; init; }
    public KumiryoOnlineCatalog? LastSuccessfulOnlineCheck { get; init; }
}

public sealed class KumiryoTemplateCatalog
{
    private const int MaximumObjectBytes = 1024 * 1024;
    private const string PublicKeyBase64 =
        "MFkwEwYHKoZIzj0CAQYIKoZIzj0DAQcDQgAEw3eka+HHzGyw1D9iKmUWsKlbGr2R2RGGyoz5E9UYnO1WCZYgkTsmwbnQTL/7HPXkTc9MqXmCDx/LlBk7vnoPbQ==";
    private static readonly HashSet<string> AllowedHosts =
        ["raw.githubusercontent.com", "github.com", "cdn.jsdelivr.net"];
    private static readonly Uri[] MirrorRoots =
    [
        new("https://raw.githubusercontent.com/lizhengyi3003/FeiChuan-Toolbox-Kumiryo-Templates/main/"),
        new("https://github.com/lizhengyi3003/FeiChuan-Toolbox-Kumiryo-Templates/raw/refs/heads/main/"),
        new("https://cdn.jsdelivr.net/gh/lizhengyi3003/FeiChuan-Toolbox-Kumiryo-Templates@main/")
    ];
    private static readonly HttpClient SharedClient = CreateHttpClient();
    private static readonly object CacheWriteLock = new();

    private readonly HttpClient _client;
    private readonly string _cacheRoot;
    private readonly IReadOnlyList<Uri> _mirrorRoots;
    private readonly string _publicKeyBase64;
    public KumiryoOnlineCheck CheckStatus { get; private set; } = new(KumiryoOnlineCheckState.NotChecked);

    internal KumiryoTemplateCatalog(
        HttpClient client,
        string cacheRoot,
        IReadOnlyList<Uri> mirrorRoots,
        string publicKeyBase64)
    {
        _client = client;
        _cacheRoot = Path.GetFullPath(cacheRoot);
        _mirrorRoots = mirrorRoots;
        _publicKeyBase64 = publicKeyBase64;
    }

    public static KumiryoTemplateCatalog CreateDefault() =>
        new(SharedClient, Path.Combine(KumiryoConfiguration.Root, "template-catalog-cache"), MirrorRoots, PublicKeyBase64);

    public async Task<KumiryoTemplateCatalogResult> ResolveAsync(
        string targetVersion,
        bool offline = false,
        CancellationToken cancellationToken = default)
    {
        if (!Version.TryParse(targetVersion, out _))
            throw new InvalidDataException("Kumiryo 客户端版本格式无效。");

        CachePointer? currentPointer = TryReadCurrentPointer();
        var previous = CheckStatus.LastSuccess?.ClientVersion == targetVersion ? CheckStatus.LastSuccess : null;
        previous ??= TryReadOnlineHistory(currentPointer, targetVersion);
        var attemptedAt = DateTimeOffset.UtcNow;
        CheckStatus = new(offline ? KumiryoOnlineCheckState.Offline : KumiryoOnlineCheckState.Checking, attemptedAt, previous);
        Exception? lastFailure = null;
        var mirrorFailures = new List<string>();
        if (!offline)
        {
            using var resolveTimeout = CancellationTokenSource.CreateLinkedTokenSource(cancellationToken);
            resolveTimeout.CancelAfter(TimeSpan.FromSeconds(30));
            foreach (var mirrorRoot in _mirrorRoots)
            {
                try
                {
                    var result = await LoadFromMirror(mirrorRoot, targetVersion, currentPointer, resolveTimeout.Token);
                    var success = new KumiryoOnlineCatalog(result.Sequence, result.CatalogHash, targetVersion, DateTimeOffset.UtcNow, mirrorRoot.Host);
                    // A cache hit after a fresh signed online catalog check is still an online success.
                    SaveOnlineCheck(success);
                    CheckStatus = new(KumiryoOnlineCheckState.Succeeded, attemptedAt, success);
                    return result with { LastSuccessfulOnlineCheck = success };
                }
                catch (OperationCanceledException) when (cancellationToken.IsCancellationRequested)
                {
                    CheckStatus = new(KumiryoOnlineCheckState.Failed, attemptedAt, previous);
                    throw;
                }
                catch (OperationCanceledException error)
                {
                    lastFailure = error;
                    mirrorFailures.Add($"{mirrorRoot.Host}: {error.GetType().Name}");
                    break;
                }
                catch (Exception error) when (IsCatalogFailure(error))
                {
                    lastFailure = error;
                    mirrorFailures.Add($"{mirrorRoot.Host}: {error.GetType().Name} · {error.Message}");
                }
            }
        }

        CheckStatus = new(offline ? KumiryoOnlineCheckState.Offline : KumiryoOnlineCheckState.Failed, attemptedAt, previous);
        var cached = TryLoadCurrentCache(targetVersion);
        if (cached is not null)
            return cached;

        string detail = lastFailure is null
            ? "没有有效的签名目录或可用缓存。"
            : $"最后一次下载失败：{lastFailure.GetType().Name} · " +
              (lastFailure is CryptographicException ? lastFailure.Message : KumiryoConfiguration.SafeError(lastFailure));
        if (mirrorFailures.Count > 0)
            detail += " 镜像结果：" + string.Join("；", mirrorFailures);
        throw new IOException("没有可用的已验证 Kumiryo 模板，且无法访问有效缓存。" + detail, lastFailure);
    }

    private async Task<KumiryoTemplateCatalogResult> LoadFromMirror(
        Uri mirrorRoot,
        string targetVersion,
        CachePointer? currentPointer,
        CancellationToken cancellationToken)
    {
        byte[] catalogBytes = await DownloadBounded(new Uri(mirrorRoot, "catalog.json"), cancellationToken);
        byte[] signatureBytes = await DownloadBounded(new Uri(mirrorRoot, "catalog.json.sig"), cancellationToken);
        VerifySignature(catalogBytes, signatureBytes);

        var catalog = JsonSerializer.Deserialize<CatalogManifest>(catalogBytes, Contract.Json)
            ?? throw new InvalidDataException("模板目录为空。");
        ValidateCatalog(catalog);

        string catalogHash = Hash(catalogBytes);
        if (currentPointer is not null &&
            (catalog.Sequence < currentPointer.Sequence ||
             catalog.Sequence == currentPointer.Sequence && catalogHash != currentPointer.CatalogHash))
            throw new InvalidDataException("模板目录版本早于本机已验证版本，已拒绝回退。");

        var cached = TryReadCacheForHash(catalogHash, targetVersion);
        if (cached is not null && cached.Sequence == catalog.Sequence)
            return cached with { Source = mirrorRoot.Host };

        CatalogTemplate entry = catalog.Templates.SingleOrDefault(item => item.ClientVersion == targetVersion)
            ?? throw new InvalidDataException("模板目录不支持当前 Kumiryo 客户端版本。");
        byte[] templateBytes = await DownloadBounded(new Uri(mirrorRoot, entry.File), cancellationToken);
        if (Hash(templateBytes) != entry.Sha256)
            throw new InvalidDataException("Kumiryo 模板文件摘要不一致。");

        var template = JsonSerializer.Deserialize<KumiryoTemplate>(templateBytes, Contract.Json)
            ?? throw new InvalidDataException("Kumiryo 模板文件为空。");
        KumiryoConfigPlan.Validate(template);
        if (template.Schema != entry.TemplateSchema || template.SourceVersion != targetVersion)
            throw new InvalidDataException("Kumiryo 模板版本与目录登记不一致。");

        SaveCache(catalogBytes, signatureBytes, catalogHash, catalog.Sequence, targetVersion, templateBytes);
        return new(template, catalog.Sequence, catalogHash, false, mirrorRoot.Host)
        { PublishedAtUtc = DateTimeOffset.Parse(catalog.PublishedAtUtc) };
    }

    private void ValidateCatalog(CatalogManifest catalog)
    {
        if (catalog.CatalogSchema != 1 || catalog.Channel != "stable" || catalog.Sequence < 1)
            throw new InvalidDataException("模板目录元数据无效。");
        if (!DateTimeOffset.TryParse(catalog.PublishedAtUtc, out _) ||
            catalog.SourceCommit.Length != 40 || catalog.SourceCommit.Any(character => !Uri.IsHexDigit(character)))
            throw new InvalidDataException("模板目录发布元数据无效。");
        if (!Version.TryParse(catalog.MinimumToolboxVersion, out var minimumVersion) ||
            !Version.TryParse(Contract.ProductVersion, out var currentVersion) ||
            currentVersion < minimumVersion)
            throw new InvalidDataException("模板目录要求更新版本的工具箱。");
        if (catalog.Templates.Count == 0 || catalog.Templates.Count > 16)
            throw new InvalidDataException("模板目录条目数量无效。");

        var versions = new HashSet<string>(StringComparer.Ordinal);
        foreach (var entry in catalog.Templates)
        {
            if (!Version.TryParse(entry.ClientVersion, out _) || !versions.Add(entry.ClientVersion) ||
                entry.TemplateSchema != 1 ||
                entry.Sha256.Length != 64 ||
                entry.Sha256.Any(character => !Uri.IsHexDigit(character)) ||
                !entry.File.Equals($"templates/kumiryo/{entry.ClientVersion}.json", StringComparison.Ordinal))
                throw new InvalidDataException("模板目录文件登记无效。");
        }
    }

    private void VerifySignature(byte[] catalogBytes, byte[] signatureBytes)
    {
        if (catalogBytes.Length > MaximumObjectBytes || signatureBytes.Length > 512)
            throw new InvalidDataException("模板目录或签名超过大小上限。");

        byte[] signature;
        try
        {
            signature = Convert.FromBase64String(Encoding.UTF8.GetString(signatureBytes).Trim());
        }
        catch (FormatException error)
        {
            throw new InvalidDataException("模板目录签名编码无效。", error);
        }

        using var key = ECDsa.Create();
        key.ImportSubjectPublicKeyInfo(Convert.FromBase64String(_publicKeyBase64), out _);
        if (!key.VerifyData(catalogBytes, signature, HashAlgorithmName.SHA256))
            throw new CryptographicException(
                $"模板目录签名校验失败。目录 SHA-256：{Hash(catalogBytes)}；签名 SHA-256：{Hash(signatureBytes)}。");
    }

    private async Task<byte[]> DownloadBounded(Uri uri, CancellationToken cancellationToken)
    {
        for (int redirectCount = 0; redirectCount <= 3; redirectCount++)
        {
            EnsureAllowedUri(uri);
            using var response = await _client.GetAsync(uri, HttpCompletionOption.ResponseHeadersRead, cancellationToken);
            if (IsRedirect(response.StatusCode))
            {
                if (redirectCount == 3 || response.Headers.Location is not Uri location)
                    throw new InvalidDataException("模板下载重定向次数超过限制或缺少目标地址。");
                uri = new Uri(uri, location);
                EnsureAllowedUri(uri);
                continue;
            }

            if (response.RequestMessage?.RequestUri is not Uri finalUri || finalUri != uri)
                throw new InvalidDataException("模板下载发生了不允许的重定向。");
            response.EnsureSuccessStatusCode();
            if (response.Content.Headers.ContentLength is long length && length > MaximumObjectBytes)
                throw new InvalidDataException("模板下载对象超过大小上限。");

            await using var input = await response.Content.ReadAsStreamAsync(cancellationToken);
            using var output = new MemoryStream();
            byte[] buffer = new byte[8192];
            while (true)
            {
                int read = await input.ReadAsync(buffer, cancellationToken);
                if (read == 0)
                    break;
                if (output.Length + read > MaximumObjectBytes)
                    throw new InvalidDataException("模板下载对象超过大小上限。");
                output.Write(buffer, 0, read);
            }
            return output.ToArray();
        }

        throw new InvalidDataException("模板下载重定向次数超过限制。");
    }

    private static void EnsureAllowedUri(Uri uri)
    {
        if (uri.Scheme != Uri.UriSchemeHttps || !AllowedHosts.Contains(uri.Host))
            throw new InvalidDataException("模板下载地址不在允许范围。");
    }

    private static bool IsRedirect(HttpStatusCode statusCode) =>
        statusCode is HttpStatusCode.MovedPermanently or HttpStatusCode.Redirect or HttpStatusCode.RedirectMethod or
            HttpStatusCode.TemporaryRedirect or HttpStatusCode.PermanentRedirect;

    private void SaveCache(
        byte[] catalogBytes,
        byte[] signatureBytes,
        string catalogHash,
        long sequence,
        string targetVersion,
        byte[] templateBytes)
    {
        lock (CacheWriteLock)
        {
            CachePointer? existing = TryReadCurrentPointer();
            if (existing is not null &&
                (sequence < existing.Sequence || sequence == existing.Sequence && catalogHash != existing.CatalogHash))
                throw new InvalidDataException("模板缓存写入会覆盖更新的已验证目录，已拒绝回退。");

            KumiryoPrivateFiles.Directory(_cacheRoot);
            string versionRoot = Path.Combine(_cacheRoot, catalogHash);
            KumiryoPrivateFiles.Directory(versionRoot);
            KumiryoPrivateFiles.Atomic(Path.Combine(versionRoot, "catalog.json"), Encoding.UTF8.GetString(catalogBytes));
            KumiryoPrivateFiles.Atomic(Path.Combine(versionRoot, "catalog.json.sig"), Encoding.UTF8.GetString(signatureBytes));
            KumiryoPrivateFiles.Directory(Path.Combine(versionRoot, "templates"));
            KumiryoPrivateFiles.Atomic(Path.Combine(versionRoot, "templates", targetVersion + ".json"), Encoding.UTF8.GetString(templateBytes));
            KumiryoPrivateFiles.Atomic(Path.Combine(_cacheRoot, "current.json"),
                JsonSerializer.Serialize(new CachePointer(catalogHash, sequence), Contract.Json));
        }
    }

    private CachePointer? TryReadCurrentPointer()
    {
        try
        {
            string pointerPath = Path.Combine(_cacheRoot, "current.json");
            KumiryoPrivateFiles.NoLinks(pointerPath);
            if (!File.Exists(pointerPath))
                return null;

            var pointer = Contract.Decode<CachePointer>(KumiryoPrivateFiles.Read(pointerPath));
            if (pointer.Sequence < 1 || pointer.CatalogHash.Length != 64 || pointer.CatalogHash.Any(character => !Uri.IsHexDigit(character)))
                return null;

            string versionRoot = Path.Combine(_cacheRoot, pointer.CatalogHash);
            byte[] catalogBytes = ReadBounded(Path.Combine(versionRoot, "catalog.json"));
            byte[] signatureBytes = ReadBounded(Path.Combine(versionRoot, "catalog.json.sig"));
            if (Hash(catalogBytes) != pointer.CatalogHash)
                return null;

            VerifySignature(catalogBytes, signatureBytes);
            var catalog = JsonSerializer.Deserialize<CatalogManifest>(catalogBytes, Contract.Json);
            if (catalog is null || catalog.Sequence != pointer.Sequence)
                return null;
            ValidateCatalog(catalog);
            return pointer;
        }
        catch (Exception error) when (IsCatalogFailure(error))
        {
            return null;
        }
    }

    private void SaveOnlineCheck(KumiryoOnlineCatalog success)
    {
        lock (CacheWriteLock)
        {
            var pointer = TryReadCurrentPointer();
            if (pointer is not null && (pointer.Sequence > success.Sequence ||
                pointer.Sequence == success.Sequence && pointer.CatalogHash != success.CatalogHash))
                throw new InvalidDataException("在线检查期间模板缓存已改变，请重新检查。");
            // Keep the existing pointer schema readable by older application versions.
            KumiryoPrivateFiles.Atomic(Path.Combine(_cacheRoot, "online-check.json"), Contract.Encode(success));
        }
    }

    private KumiryoOnlineCatalog? TryReadOnlineHistory(CachePointer? pointer, string targetVersion)
    {
        if (pointer is null) return null;
        try
        {
            var history = JsonSerializer.Deserialize<KumiryoOnlineCatalog>(
                ReadBounded(Path.Combine(_cacheRoot, "online-check.json")), Contract.Json);
            return history is not null && history.Sequence == pointer.Sequence && history.CatalogHash == pointer.CatalogHash &&
                history.ClientVersion == targetVersion && TryReadCacheForHash(history.CatalogHash, targetVersion) is not null
                    ? history : null;
        }
        catch (Exception error) when (IsCatalogFailure(error)) { return null; }
    }

    private KumiryoTemplateCatalogResult? TryLoadCurrentCache(string targetVersion)
    {
        CachePointer? pointer = TryReadCurrentPointer();
        if (pointer is null)
            return null;

        var cached = TryReadCacheForHash(pointer.CatalogHash, targetVersion);
        return cached?.Sequence == pointer.Sequence ? cached : null;
    }

    private KumiryoTemplateCatalogResult? TryReadCacheForHash(string catalogHash, string targetVersion)
    {
        if (catalogHash.Length != 64 || catalogHash.Any(character => !Uri.IsHexDigit(character)))
            return null;

        try
        {
            string versionRoot = Path.Combine(_cacheRoot, catalogHash);
            byte[] catalogBytes = ReadBounded(Path.Combine(versionRoot, "catalog.json"));
            byte[] signatureBytes = ReadBounded(Path.Combine(versionRoot, "catalog.json.sig"));
            if (Hash(catalogBytes) != catalogHash)
                return null;
            VerifySignature(catalogBytes, signatureBytes);

            var catalog = JsonSerializer.Deserialize<CatalogManifest>(catalogBytes, Contract.Json);
            if (catalog is null)
                return null;
            ValidateCatalog(catalog);
            var entry = catalog.Templates.SingleOrDefault(item => item.ClientVersion == targetVersion);
            if (entry is null)
                return null;

            byte[] templateBytes = ReadBounded(Path.Combine(versionRoot, "templates", targetVersion + ".json"));
            if (Hash(templateBytes) != entry.Sha256)
                return null;
            var template = JsonSerializer.Deserialize<KumiryoTemplate>(templateBytes, Contract.Json);
            if (template is null)
                return null;
            KumiryoConfigPlan.Validate(template);
            if (template.Schema != entry.TemplateSchema || template.SourceVersion != targetVersion)
                return null;
            return new(template, catalog.Sequence, catalogHash, true, "verified-cache")
            { PublishedAtUtc = DateTimeOffset.Parse(catalog.PublishedAtUtc) };
        }
        catch (Exception error) when (IsCatalogFailure(error))
        {
            return null;
        }
    }

    private static byte[] ReadBounded(string path)
    {
        KumiryoPrivateFiles.NoLinks(path);
        var file = new FileInfo(path);
        if (!file.Exists || file.Length > MaximumObjectBytes)
            throw new InvalidDataException("模板缓存对象不存在或超过大小上限。");
        return File.ReadAllBytes(path);
    }

    private static bool IsCatalogFailure(Exception error) =>
        error is HttpRequestException or IOException or InvalidDataException or JsonException or
            CryptographicException or FormatException or UnauthorizedAccessException or ArgumentException or TaskCanceledException;

    private static string Hash(byte[] bytes) =>
        Convert.ToHexString(SHA256.HashData(bytes)).ToLowerInvariant();

    private static HttpClient CreateHttpClient()
    {
        var handler = new HttpClientHandler { AllowAutoRedirect = false };
        var client = new HttpClient(handler) { Timeout = TimeSpan.FromSeconds(8) };
        client.DefaultRequestHeaders.UserAgent.Add(new ProductInfoHeaderValue("FeiChuanToolbox", Contract.ProductVersion));
        client.DefaultRequestHeaders.Accept.Add(new MediaTypeWithQualityHeaderValue("application/json"));
        return client;
    }

    private sealed class CatalogManifest
    {
        public int CatalogSchema { get; set; }
        public string Channel { get; set; } = "";
        public long Sequence { get; set; }
        public string PublishedAtUtc { get; set; } = "";
        public string SourceCommit { get; set; } = "";
        public string MinimumToolboxVersion { get; set; } = "";
        public List<CatalogTemplate> Templates { get; set; } = [];
    }

    private sealed class CatalogTemplate
    {
        public string ClientVersion { get; set; } = "";
        public string File { get; set; } = "";
        public string Sha256 { get; set; } = "";
        public int TemplateSchema { get; set; }
    }

    private sealed record CachePointer(string CatalogHash, long Sequence);
}
