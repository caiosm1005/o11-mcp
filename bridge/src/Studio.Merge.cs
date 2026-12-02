using System.Collections.Concurrent;
using System.Reflection;

namespace ServiceStudioBridge;

/// <summary>
/// Comparing a module open in Service Studio with a version on the server, and merging that version
/// into it, as Compare and Merge does but with no window. The server version and the tab's base (the
/// version both have in common, which Service Studio finds by the tab's version hashes) download as
/// Service Studio's own merge with the server does (IPublishedRevisionMergeService.
/// DownloadAndLoadForeignAndBaseESpace); Service Studio's merge engine (ServiceStudio.Merge.MatchTree,
/// with automatic merge on) compares the three under its progress window; and the merge runs as one
/// undoable command (CompareAndMergeCommands.Merge), which also records the tab as based on that
/// version (MatchTree.MarkESpaceMergedWithForeign), so a publish no longer finds a concurrent
/// publication. Each runs as a job on the tab's queue: a call waits a while for it, and a call with the
/// same arguments picks up a job still running.
/// </summary>
internal static partial class Studio
{
    private sealed record MergeApi(
        ConstructorInfo NewTree,
        PropertyInfo AllMatches,
        PropertyInfo HasNoDifferences,
        PropertyInfo HasUnresolvedConflicts,
        MethodInfo TreeDispose,
        MethodInfo MarkMerged,
        PropertyInfo IsMergeUnit,
        PropertyInfo Difference,
        PropertyInfo MatchUnresolved,
        PropertyInfo MatchConflicts,
        PropertyInfo LocalObject,
        PropertyInfo ForeignObject,
        PropertyInfo BaseObject,
        PropertyInfo Parent,
        PropertyInfo MergeAction,
        MethodInfo SetIsChecked,
        Type MergeUnitCheck,
        MethodInfo ApplyMerge,
        PropertyInfo Factory,
        MethodInfo CreateService,
        MethodInfo CreateLoader,
        MethodInfo DownloadSides,
        MethodInfo GetLoggers,
        PropertyInfo MergeLogger,
        MethodInfo SlowOperation,
        object CompareOperationId,
        MethodInfo Execute,
        MethodInfo Close,
        MethodInfo RemoveInvalidAnonymousTypes);

    private static MergeApi? mergeApi;

    /// <summary>The public Service Studio members compareModule and mergeModule read and call.</summary>
    private static MergeApi MergeMembers()
    {
        if (mergeApi != null)
        {
            return mergeApi;
        }

        const BindingFlags Instance = BindingFlags.Public | BindingFlags.Instance;
        const BindingFlags Static = BindingFlags.Public | BindingFlags.Static;
        var abstractObject = Reflect.FindType("ServiceStudio.Model.AbstractObject", "ServiceStudio.Framework");
        var tree = Reflect.FindType("ServiceStudio.Merge.MatchTree", "ServiceStudio.Framework");
        var match = Reflect.FindType("ServiceStudio.Merge.Match", "ServiceStudio.Framework");
        var utils = Reflect.FindType("ServiceStudio.Merge.MergeUtils", "ServiceStudio.Framework");
        var check = Reflect.FindType("ServiceStudio.Framework.Merge.MergeUnitCheck", "ServiceStudio.Framework");
        var eSpace = Reflect.FindType("ServiceStudio.Model.ESpace", "ServiceStudio.Framework");
        var tab = Reflect.FindType("ServiceStudio.Presenter.IAggregatorPresenter", "ServiceStudio.Presenter");
        var topLevel = Reflect.FindType("ServiceStudio.Presenter.ITopLevelPresenter", "ServiceStudio.Presenter");
        var factory = Reflect.FindType("ServiceStudio.Presenter.ServicesFactory", "ServiceStudio.Presenter");
        var factoryInterface = Reflect.FindType("ServiceStudio.Presenter.IServicesFactory", "ServiceStudio.Presenter");
        var service = Reflect.FindType("ServiceStudio.Presenter.Merge.PublishedRevisionMerge.IPublishedRevisionMergeService", "ServiceStudio.Presenter");
        var runtime = Reflect.FindType("ServiceStudio.Presenter.RuntimeImplementation", "ServiceStudio.Presenter");
        var operationId = Reflect.FindType("ServiceStudio.Model.VerySlowOperationId", "ServiceStudio.Framework");
        PropertyInfo Property(Type type, string name) => type.GetProperty(name, Instance) ?? throw new BridgeException($"{type.Name}.{name} is missing");
        MethodInfo Method(Type type, string name, BindingFlags flags, params Type[] parameters) =>
            type.GetMethod(name, flags, parameters) ?? throw new BridgeException($"{type.Name}.{name} is missing");

        var download = service.GetMethod("DownloadAndLoadForeignAndBaseESpace", Instance)
            ?? throw new BridgeException("IPublishedRevisionMergeService.DownloadAndLoadForeignAndBaseESpace is missing");
        var loggers = Reflect.FindType("OutSystems.Model.Presenter.FrameworkObjectExtensions", "ServiceStudio.Framework").GetMethods(Static)
                .FirstOrDefault(m => m.Name == "GetLoggers" && m.GetParameters() is [{ ParameterType.Name: "IBaseTopLevelPresenter" }])
            ?? throw new BridgeException("FrameworkObjectExtensions.GetLoggers(IBaseTopLevelPresenter) is missing");
        var execute = Reflect.FindType("ServiceStudio.Commands.Command", "ServiceStudio.Framework").GetMethods(Static)
                .SingleOrDefault(m => m.Name == "Execute" && m.GetParameters() is { Length: 3 } p && p[1].ParameterType == typeof(string) && p[2].ParameterType == typeof(Action))
            ?? throw new BridgeException("Command.Execute(context, string, Action) is missing");
        var slow = runtime.GetMethods(Static)
                .FirstOrDefault(m => m.Name == "DoVerySlowOperation" && m.GetParameters() is { Length: 5 } p && p[0].ParameterType == topLevel
                    && p[1].ParameterType == typeof(string) && p[2].ParameterType == typeof(Action) && p[3].ParameterType == operationId)
            ?? throw new BridgeException("RuntimeImplementation.DoVerySlowOperation(ITopLevelPresenter, string, Action, VerySlowOperationId, …) is missing");
        return mergeApi = new MergeApi(
            tree.GetConstructor([abstractObject, abstractObject, abstractObject, typeof(bool), typeof(bool)])
                ?? throw new BridgeException("MatchTree(local, foreign, base, matchByStructure, automaticMerge) is missing"),
            Property(tree, "AllMatches"),
            Property(tree, "HasNoDifferences"),
            Property(tree, "HasUnresolvedConflicts"),
            Method(tree, "Dispose", Instance),
            Method(tree, "MarkESpaceMergedWithForeign", Instance),
            Property(match, "IsMergeUnit"),
            Property(match, "VisibleDifference"),
            Property(match, "HasUnresolvedConflicts"),
            Property(match, "HasConflicts"),
            Property(match, "LocalObject"),
            Property(match, "ForeignObject"),
            Property(match, "BaseObject"),
            Property(match, "Parent"),
            Property(match, "MergeAction"),
            Method(utils, "SetIsChecked", Static, match, check, typeof(bool), typeof(bool)),
            check,
            Method(Reflect.FindType("ServiceStudio.Presenter.Commands.CompareAndMergeCommands", "ServiceStudio.Presenter"), "Merge", Static, topLevel, tree),
            factory.GetProperty("Instance", Static) ?? throw new BridgeException("ServicesFactory.Instance is missing"),
            Method(factoryInterface, "CreatePublishedRevisionMergeService", Instance, tab, Reflect.FindType("ServiceStudio.Presenter.Revisions.IESpaceRevisionLoader", "ServiceStudio.Presenter")),
            Method(factoryInterface, "CreateESpaceRevisionLoader", Instance),
            download,
            loggers,
            Property(loggers.ReturnType, "MergeLogger"),
            slow,
            Enum.Parse(operationId, "CompareAndMerge"),
            execute,
            Method(eSpace, "Close", Instance),
            Method(eSpace, "RemoveInvalidAnonymousTypes", Instance, typeof(bool)));
    }

    /// <summary>The three sides of a comparison and the engine's tree over them; disposing closes the downloaded modules.</summary>
    private sealed class MergeSides(MergeApi api, object local, object foreign, object? baseESpace, object? tree) : IDisposable
    {
        public object Local => local;

        public object Foreign => foreign;

        public object? Base => baseESpace;

        public object Tree => tree ?? throw new BridgeException("The comparison wasn't built.");

        public void Dispose()
        {
            try
            {
                if (tree != null)
                {
                    api.TreeDispose.Invoke(tree, null);
                }
            }
            catch (Exception ex)
            {
                Log.Info($"Disposing a comparison: {Reflect.Unwrap(ex).Message}");
            }

            // As Service Studio does: the downloaded modules close off the UI thread.
            foreach (var downloaded in new[] { foreign, baseESpace }.Where(e => e != null))
            {
                _ = Task.Run(() =>
                {
                    try
                    {
                        api.Close.Invoke(downloaded, null);
                    }
                    catch (Exception ex)
                    {
                        Log.Info($"Closing a module downloaded for a comparison: {Reflect.Unwrap(ex).Message}");
                    }
                });
            }
        }
    }

    /// <summary>
    /// Downloads the server version (versionId, 0 for the published one) and the tab's base, and builds
    /// the engine's tree over them with automatic merge on, as Service Studio's merge with the server
    /// does (call in the tab's context).
    /// </summary>
    private static MergeSides LoadSides(MergeApi api, object tab, object local, int versionId, string module)
    {
        var service = api.CreateService.Invoke(api.Factory.GetValue(null), [tab, api.CreateLoader.Invoke(api.Factory.GetValue(null), null)])
            ?? throw new BridgeException("Service Studio gave no merge service.");
        var logger = api.MergeLogger.GetValue(api.GetLoggers.Invoke(null, [tab]));
        var args = new object?[] { local, versionId, null, logger, "[Bridge]", false };
        var sides = api.DownloadSides.Invoke(service, args);
        if (args[5] is true)
        {
            throw new BridgeException($"Downloading {module}'s server version was cancelled in Service Studio.");
        }

        var foreign = sides?.GetType().GetField("Item1")?.GetValue(sides)
            ?? throw new BridgeException($"Service Studio couldn't download or load {module}'s server version: look in Service Studio for a message.");
        var baseESpace = sides!.GetType().GetField("Item2")?.GetValue(sides);
        object? tree = null;
        try
        {
            api.SlowOperation.Invoke(null, [tab, $"Comparing {module}", (Action)(() => tree = api.NewTree.Invoke([local, foreign, baseESpace, false, true])),
                api.CompareOperationId, null]);
            return new MergeSides(api, local, foreign, baseESpace, tree ?? throw new BridgeException($"Service Studio didn't compare {module}."));
        }
        catch
        {
            new MergeSides(api, local, foreign, baseESpace, tree).Dispose();
            throw;
        }
    }

    private const int DifferenceNotInitialized = 0x2, DifferenceDifferent = 0x4,
        AddedToLocal = 0x10, AddedToForeign = 0x20, RemovedFromLocal = 0x40, RemovedFromForeign = 0x80,
        ChangedInLocal = 0x100, ChangedInForeign = 0x200, Conflict = 0x400,
        DifferenceInLocalMergeUnit = 0x2000, DifferenceInForeignMergeUnit = 0x4000, ConflictInMergeUnit = 0x8000;

    private const int LocalSide = AddedToLocal | RemovedFromLocal | ChangedInLocal | DifferenceInLocalMergeUnit;
    private const int ForeignSide = AddedToForeign | RemovedFromForeign | ChangedInForeign | DifferenceInForeignMergeUnit;
    private const int Conflicts = Conflict | ConflictInMergeUnit;

    /// <summary>A merge unit that differs: what the Compare and Merge window lists.</summary>
    private sealed record MergeElement(object Match, string Kind, string? Name, string? Key, string Path, string Side, string Change, bool Conflict, bool Unresolved, string Action);

    /// <summary>The merge units that differ, as the engine has them now.</summary>
    private static List<MergeElement> Differences(MergeApi api, object tree)
    {
        var elements = new List<MergeElement>();
        foreach (var match in Reflect.Enumerate(api.AllMatches.GetValue(tree)))
        {
            if (api.IsMergeUnit.GetValue(match) is not true)
            {
                continue;
            }

            var difference = Convert.ToInt32(api.Difference.GetValue(match));
            if ((difference & (LocalSide | ForeignSide | Conflicts | DifferenceDifferent)) == 0 || difference == DifferenceNotInitialized)
            {
                continue;
            }

            var obj = api.LocalObject.GetValue(match) ?? api.ForeignObject.GetValue(match) ?? api.BaseObject.GetValue(match);
            if (obj == null || obj.GetType().Name == "ESpace")
            {
                continue;
            }

            var local = (difference & LocalSide) != 0;
            var foreign = (difference & ForeignSide) != 0;
            var conflict = (difference & Conflicts) != 0 || api.MatchConflicts.GetValue(match) is true;
            var side = conflict ? "both" : local && foreign ? "both" : local ? "local" : foreign ? "foreign" : "unknown";
            var change = (difference & (AddedToLocal | AddedToForeign)) != 0 ? "added"
                : (difference & (RemovedFromLocal | RemovedFromForeign)) != 0 ? "removed"
                : "changed";
            elements.Add(new MergeElement(
                match,
                obj.GetType().Name,
                Reflect.TryGet(obj, "Name") as string,
                KeyText(Reflect.TryGet(obj, "Key")),
                MatchPath(api, match),
                side,
                change,
                conflict,
                api.MatchUnresolved.GetValue(match) is true,
                api.MergeAction.GetValue(match)?.ToString() ?? "None"));
        }

        return elements.OrderBy(e => e.Path, StringComparer.OrdinalIgnoreCase).ToList();
    }

    /// <summary>An object key as text, as Service Studio writes it.</summary>
    private static string? KeyText(object? key) => key?.ToString();

    /// <summary>A match's path: the names of its objects from below the module down to it.</summary>
    private static string MatchPath(MergeApi api, object match)
    {
        var names = new List<string>();
        for (var m = match; m != null; m = api.Parent.GetValue(m))
        {
            var obj = api.LocalObject.GetValue(m) ?? api.ForeignObject.GetValue(m) ?? api.BaseObject.GetValue(m);
            if (obj == null || obj.GetType().Name == "ESpace")
            {
                break;
            }

            if (Reflect.TryGet(obj, "Name") is string { Length: > 0 } name)
            {
                names.Add(name);
            }
        }

        names.Reverse();
        return "/" + string.Join("/", names);
    }

    /// <summary>What a merge does to an element: the engine's MergeAction, as the result reads it.</summary>
    private static string Outcome(MergeElement e) => e.Unresolved ? "unresolved" : e.Action switch
    {
        "None" => "keeps the tab's",
        "Create" => "takes the server's (added)",
        "Delete" => "takes the server's (removed)",
        "Update" => "takes the server's",
        "Merge" => "merges both",
        _ => e.Action,
    };

    private static object Describe(MergeElement e) => new
    {
        e.Kind,
        e.Name,
        e.Key,
        e.Path,
        Changed = e.Side switch { "local" => "in the tab", "foreign" => "on the server", "both" => "in both", _ => "unknown (no common version)" },
        e.Change,
        Conflict = e.Conflict ? true : (bool?)null,
        Merge = Outcome(e),
    };

    /// <summary>Jobs on a tab's queue, by tool, tab and arguments, so a call can pick up one still running.</summary>
    private static readonly ConcurrentDictionary<string, (Task<object> Job, DateTime Started)> MergeJobs = new(StringComparer.Ordinal);

    /// <summary>How long a call waits for its job before saying it's still running.</summary>
    private static readonly TimeSpan MergeCallWait = TimeSpan.FromSeconds(45);

    /// <summary>
    /// Runs body on the tab's queue as a job, or picks up the job these arguments already started, and
    /// waits for it a while: its result, or a "running" status to call again for.
    /// </summary>
    private static object MergeJob(Connection connection, object tab, string module, string tool, string arguments, Func<object> body)
    {
        var jobKey = $"{tool}|{TabId(tab)}|{arguments}";
        if (!MergeJobs.TryGetValue(jobKey, out var job))
        {
            var other = MergeJobs.Keys.FirstOrDefault(k => k.Split('|')[1] == TabId(tab));
            if (other != null)
            {
                throw new BridgeException($"A {other.Split('|')[0]} on {module} is still running with other arguments: call it again as before for its result first.");
            }

            var done = new TaskCompletionSource<object>(TaskCreationOptions.RunContinuationsAsynchronously);
            InContext(tab, $"{tool} on {module}", () =>
            {
                try
                {
                    done.TrySetResult(body());
                }
                catch (Exception ex)
                {
                    done.TrySetException(Reflect.Unwrap(ex));
                }
            }, wait: false);
            job = (done.Task, DateTime.UtcNow);
            MergeJobs[jobKey] = job;
        }

        if (!job.Job.Wait(MergeCallWait))
        {
            var dialogs = TryOpenDialogs() is { Count: > 0 } open ? $" Service Studio shows {string.Join("; ", open.Select(d => $"\"{d.Title}\""))}." : string.Empty;
            return Scoped(connection, new
            {
                Module = module,
                Status = "running",
                Note = $"Service Studio is still at it ({(int)(DateTime.UtcNow - job.Started).TotalSeconds} s so far: downloading the server version and the tab's base, then "
                    + $"comparing).{dialogs} Call {tool} again with the same arguments for the result.",
            });
        }

        MergeJobs.TryRemove(jobKey, out _);
        try
        {
            return Scoped(connection, job.Job.Result);
        }
        catch (AggregateException ex)
        {
            throw Reflect.Unwrap(ex);
        }
    }

    /// <summary>The open module, refused while an edit session or a dialog has its tab.</summary>
    private static (Connection Connection, object Tab, string Name, object ESpace) MergeTarget(string? host, string module, bool forMerge)
    {
        var (connection, tab, name) = ResolveOpenModule(host, module);
        if (tab == null)
        {
            throw NotOpen(module, connection);
        }

        var eSpace = Reflect.Get(tab, "OwnerESpace") ?? throw new BridgeException($"Service Studio's tab for {name} has no module loaded yet.");
        if (forMerge && EditSessionOn(eSpace, out _) is true)
        {
            throw new BridgeException($"Service Studio's MCP server has an edit session or unmerged changes on {name}, whose next omlMerge would undo this merge: "
                + "merge what you want to keep (omlMerge), end the session (endOmlEditSession), then call mergeModule.");
        }

        if (StillBusy([ProbeTab(tab)])[0] is true)
        {
            var dialogs = OnUiThread(() => TabDialogs(tab, modal: true).Select(WindowTitle).ToList());
            throw new BridgeException(dialogs.Count > 0
                ? $"{name}'s tab has a dialog open ({string.Join("; ", dialogs.Select(d => $"\"{d}\""))}): closeDialog closes a message your own work raised; otherwise ask the user to answer it."
                : $"{name}'s tab is busy with no dialog showing: Service Studio is running something there, or holding a prompt until the tab is in front (openModule brings it forward).");
        }

        return (connection, tab, name, eSpace);
    }

    /// <summary>The server version picked (published by default), as the merge service takes it.</summary>
    private static (VersionEntry Entry, int VersionId) MergeVersion(Connection connection, string module, string? version)
    {
        var (entry, versionId, _) = Select(connection, FindModule(connection, module), version);
        return (entry ?? throw new BridgeException($"{module} has no such version: getModuleVersions lists them."), versionId);
    }

    private static object VersionInfo(VersionEntry entry) => new
    {
        entry.Version,
        Published = Reflect.TryGet(entry.Raw, "IsActive") is true,
        UploadDate = Reflect.TryGet(entry.Raw, "UploadDate"),
        Uploader = Reflect.TryGet(entry.Raw, "UploaderUsername"),
    };

    /// <summary>
    /// Compares a module open in Service Studio with a version on the server (published by default),
    /// three ways against the version both have in common, and lists what differs; changes nothing.
    /// </summary>
    public static object CompareModule(string? host, string module, string? version, int? limit)
    {
        var api = MergeMembers();
        var (connection, tab, name, eSpace) = MergeTarget(host, module, forMerge: false);
        var (entry, versionId) = MergeVersion(connection, name, version);
        return MergeJob(connection, tab, name, "compareModule", $"{versionId}|{entry.Version}", () =>
        {
            using var sides = LoadSides(api, tab, eSpace, versionId, name);
            var elements = Differences(api, sides.Tree);
            return new
            {
                Module = name,
                TabId = TabId(tab),
                Server = VersionInfo(entry),
                Base = sides.Base == null ? "none found" : "the version the tab and the server have in common",
                Summary = new
                {
                    Differences = elements.Count,
                    InTheTab = elements.Count(e => e.Side == "local"),
                    OnTheServer = elements.Count(e => e.Side == "foreign"),
                    InBoth = elements.Count(e => e.Side == "both"),
                    Conflicts = elements.Count(e => e.Conflict),
                    Unresolved = elements.Count(e => e.Unresolved),
                    MergesAutomatically = api.HasUnresolvedConflicts.GetValue(sides.Tree) is not true,
                },
                Elements = Page(elements.Select(Describe).ToList(), limit, null),
                Note = sides.Base == null
                    ? "Service Studio found no version the tab and the server have in common, so this is a two-way comparison: it can't tell which side changed."
                    : elements.Count == 0
                        ? "Nothing differs. mergeModule still records the tab as based on this version, so a publish doesn't find a concurrent publication."
                        : "Merge shows what mergeModule does by default (Service Studio's automatic resolution). mergeModule's take picks a side for an element, "
                            + "by its key or path; an unresolved conflict needs one.",
            };
        });
    }

    /// <summary>
    /// Merges a version on the server (published by default) into a module open in Service Studio, as
    /// Compare and Merge does: Service Studio's automatic resolution, with take's choices over it, as one
    /// undoable step, unsaved; the tab is then based on that version too. Refuses, changing nothing,
    /// while a conflict is unresolved.
    /// </summary>
    public static object MergeModule(string? host, string module, string? version, string? take)
    {
        var choices = ParseTake(take);
        var api = MergeMembers();
        var (connection, tab, name, eSpace) = MergeTarget(host, module, forMerge: true);
        var (entry, versionId) = MergeVersion(connection, name, version);
        return MergeJob(connection, tab, name, "mergeModule", $"{versionId}|{entry.Version}|{take}", () =>
        {
            using var sides = LoadSides(api, tab, eSpace, versionId, name);
            var context = Reflect.Call(tab, "GetPresenterContext");
            var description = $"Merge with {name} version {entry.Version}";
            if (api.HasNoDifferences.GetValue(sides.Tree) is true)
            {
                api.Execute.Invoke(null, [context, description, (Action)(() => api.MarkMerged.Invoke(sides.Tree, null))]);
                return new
                {
                    Module = name,
                    TabId = TabId(tab),
                    Server = VersionInfo(entry),
                    Status = "noDifferences",
                    Note = "Nothing differs: the tab is now recorded as based on this version as well, so a publish doesn't find a concurrent publication.",
                };
            }

            var elements = Differences(api, sides.Tree);
            var unknown = new List<string>();
            foreach (var (target, side) in choices)
            {
                var found = elements.Where(e => string.Equals(e.Key, target, StringComparison.Ordinal)
                    || string.Equals(e.Path, target, StringComparison.OrdinalIgnoreCase)
                    || string.Equals(e.Path, "/" + target.TrimStart('/'), StringComparison.OrdinalIgnoreCase)).ToList();
                if (found.Count != 1)
                {
                    unknown.Add(found.Count == 0 ? $"{target} (no element that differs has that key or path)" : $"{target} (several elements have that path: pass the key)");
                    continue;
                }

                api.SetIsChecked.Invoke(null, [found[0].Match, Enum.Parse(api.MergeUnitCheck, side), true, true]);
            }

            if (unknown.Count > 0)
            {
                throw new BridgeException($"Nothing merged: take names {string.Join("; ", unknown)}. compareModule lists the elements that differ.");
            }

            elements = Differences(api, sides.Tree);
            if (api.HasUnresolvedConflicts.GetValue(sides.Tree) is true)
            {
                var open = elements.Where(e => e.Unresolved).ToList();
                return new
                {
                    Module = name,
                    TabId = TabId(tab),
                    Server = VersionInfo(entry),
                    Status = "unresolved",
                    Note = $"Nothing merged: {open.Count} conflict(s) need a side. Call mergeModule again with take naming each (\"key=local\", \"key=foreign\" or "
                        + "\"key=both\", ;-separated), or ask the user to merge in Service Studio's Compare and Merge.",
                    Unresolved = open.Select(Describe).ToList(),
                };
            }

            var applied = elements.Select(Describe).ToList();
            api.Execute.Invoke(null, [context, description, (Action)(() =>
            {
                api.ApplyMerge.Invoke(null, [tab, sides.Tree]);
                api.RemoveInvalidAnonymousTypes.Invoke(eSpace, [false]);
            })]);
            // As CompareAndMerge leaves the tab after a merge.
            SetMember(tab, "MergeShouldNotOverrideOnNext1CP", false, required: false);
            SetMember(tab, "HasMergeUndo", false, required: false);
            Log.Info($"mergeModule merged {name} version {entry.Version} into its tab ({TabId(tab)}): {elements.Count} element(s)");
            return new
            {
                Module = name,
                TabId = TabId(tab),
                Server = VersionInfo(entry),
                Status = "merged",
                Summary = new
                {
                    KeptFromTheTab = elements.Count(e => e.Action == "None"),
                    TakenFromTheServer = elements.Count(e => e.Action is "Create" or "Update" or "Delete"),
                    MergedFromBoth = elements.Count(e => e.Action == "Merge"),
                },
                Elements = applied,
                Note = $"Merged as one undoable step (\"{description}\"), unsaved: publish it (omlPublish) when the user asks. The tab is now based on version "
                    + $"{entry.Version} as well, so the publish doesn't find a concurrent publication. Check getValidationMessages first.",
            };
        });
    }

    /// <summary>take: "key-or-path=local|foreign|both", ;-separated.</summary>
    private static List<(string Target, string Side)> ParseTake(string? take)
    {
        var choices = new List<(string, string)>();
        foreach (var part in (take ?? string.Empty).Split(';', StringSplitOptions.RemoveEmptyEntries | StringSplitOptions.TrimEntries))
        {
            var at = part.LastIndexOf('=');
            var side = at > 0 ? part[(at + 1)..].Trim().ToLowerInvariant() : string.Empty;
            if (at <= 0 || side is not ("local" or "foreign" or "both"))
            {
                throw new ArgumentException($"take's \"{part}\" isn't \"key-or-path=local\", \"=foreign\" or \"=both\".");
            }

            choices.Add((part[..at].Trim(), side switch { "local" => "Local", "foreign" => "Foreign", _ => "Both" }));
        }

        return choices;
    }
}
