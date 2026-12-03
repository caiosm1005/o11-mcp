using System.Collections;
using System.Reflection;
using System.Runtime.CompilerServices;

namespace ServiceStudioBridge;

/// <summary>
/// Prompts Service Studio holds for a tab that isn't in front. A message for a module's tab is a
/// dialog window that DialogWindow shows only once the tab's view is in its window's visual tree:
/// while another tab is selected, the window waits, unshown, for that view's AttachedToVisualTree,
/// and the tab's queue waits on the message. Service Studio's own server tells such a tab the same
/// way (StudioTabs.HasHeldDialog): its window has another tab selected, and the tab has a modal
/// dialog presenter that isn't a progress window. Selecting the tab, as a click on it does
/// (IAggregatorWindow.SelectedTopLevelPresenter, which swaps the window's view), shows the message;
/// focusing the tab's view (ITopLevelPresenter.Activate) doesn't.
/// </summary>
internal static partial class Studio
{
    private sealed record TabSelection(MethodInfo OwnerWindow, PropertyInfo Selected, PropertyInfo WindowView, PropertyInfo Dialogs);

    private static TabSelection? tabSelection;

    /// <summary>The public members the bridge selects a tab and reads its held dialogs with.</summary>
    private static TabSelection TabSelectionMembers()
    {
        if (tabSelection != null)
        {
            return tabSelection;
        }

        var topLevel = Reflect.FindType("ServiceStudio.Presenter.ITopLevelPresenter", "ServiceStudio.Presenter");
        var window = Reflect.FindType("ServiceStudio.Presenter.IAggregatorWindow", "ServiceStudio.Presenter");
        var aggregator = Reflect.FindType("ServiceStudio.Presenter.IAggregatorPresenter", "ServiceStudio.Presenter");
        return tabSelection = new TabSelection(
            topLevel.GetMethod("GetOwnerAggregatorWindow", Type.EmptyTypes) ?? throw new BridgeException("ITopLevelPresenter.GetOwnerAggregatorWindow is missing"),
            window.GetProperty("SelectedTopLevelPresenter") is { CanWrite: true } selected ? selected : throw new BridgeException("IAggregatorWindow.SelectedTopLevelPresenter is missing"),
            window.GetProperty("View") ?? throw new BridgeException("IAggregatorWindow.View is missing"),
            aggregator.GetProperty("ModalStandaloneEditorPresenters") ?? throw new BridgeException("IAggregatorPresenter.ModalStandaloneEditorPresenters is missing"));
    }

    /// <summary>Whether a tab's view is in its window's visual tree, where its dialogs show (call on the UI thread); true when the bridge can't tell.</summary>
    private static bool TabShown(object tab)
    {
        var view = Reflect.TryGet(tab, "View");
        return view == null || Reflect.TryCall(view, "HasVisualRoot") is not false;
    }

    /// <summary>Whether a tab is the one its window shows (call on the UI thread).</summary>
    private static bool TabInFront(object tab)
    {
        var members = TabSelectionMembers();
        var window = members.OwnerWindow.Invoke(tab, null);
        return window == null || (ReferenceEquals(members.Selected.GetValue(window), tab) && TabShown(tab));
    }

    /// <summary>
    /// Selects a module's tab in its window, as a click on the tab does (call on the UI thread):
    /// the window shows its view, and a message Service Studio held for it shows. When the window
    /// already counts the tab as selected but doesn't show its view, the window's view is told.
    /// </summary>
    private static void BringTabForward(object tab)
    {
        var members = TabSelectionMembers();
        var window = members.OwnerWindow.Invoke(tab, null) ?? throw new BridgeException("Service Studio's tab isn't in a window.");
        if (!ReferenceEquals(members.Selected.GetValue(window), tab))
        {
            members.Selected.SetValue(window, tab);
            return;
        }

        if (!TabShown(tab) && members.WindowView.GetValue(window) is { } windowView)
        {
            var selectedView = windowView.GetType().GetInterfaces()
                .Select(i => i.GetProperty("SelectedView"))
                .FirstOrDefault(p => p is { CanWrite: true })
                ?? throw new BridgeException("Service Studio's window view has no SelectedView");
            selectedView.SetValue(windowView, Reflect.Get(tab, "View"));
        }
    }

    /// <summary>
    /// The dialogs Service Studio holds for a tab until it's in front (call on the UI thread): none
    /// while the tab is in front, else its modal dialog presenters that aren't progress windows, with
    /// their window's title (set when Service Studio made the window, before it shows).
    /// </summary>
    private static List<(object Presenter, string Title)> HeldDialogs(object tab)
    {
        if (TabInFront(tab))
        {
            return [];
        }

        List<object> presenters;
        try
        {
            presenters = Reflect.Enumerate(TabSelectionMembers().Dialogs.GetValue(tab));
        }
        catch (Exception ex) when (Reflect.Unwrap(ex) is InvalidOperationException)
        {
            return [];   // the list changed as it was read: the next look sees it
        }

        return presenters
            .Where(p => Reflect.TryGet(p, "Id") is not string id || !id.StartsWith("Progress", StringComparison.Ordinal))
            .Select(p => (p, Reflect.TryGet(p, "View") is { } view ? WindowTitle(view) : "(untitled)"))
            .ToList();
    }

    /// <summary>The held dialogs' titles, for status; null when the bridge can't tell.</summary>
    private static List<string>? TryHeldTitles(object tab)
    {
        try
        {
            return HeldDialogs(tab).Select(d => d.Title).ToList();
        }
        catch (Exception)
        {
            return null;
        }
    }

    /// <summary>How often the bridge looks at the tabs Service Studio's own openModule opened.</summary>
    private static readonly TimeSpan AgentTabPoll = TimeSpan.FromSeconds(2);

    /// <summary>How many times the bridge brings one held prompt's tab forward before leaving it to the user.</summary>
    private const int MaxPromptSurfacings = 3;

    /// <summary>The held prompts the bridge brought forward, with how many times.</summary>
    private static readonly ConditionalWeakTable<object, StrongBox<int>> Surfaced = new();

    private static int agentTabWatch;

    /// <summary>Starts the watch over the tabs Service Studio's own openModule opened, once.</summary>
    public static void StartAgentTabWatch()
    {
        if (Interlocked.Exchange(ref agentTabWatch, 1) == 0)
        {
            new Thread(AgentTabWatch) { IsBackground = true, Name = "ServiceStudioBridge agent tabs" }.Start();
        }
    }

    /// <summary>
    /// Service Studio's own MCP server keeps the tabs its openModule opened in an AgentOpenedTabs
    /// singleton (its openerOfTab: tabId to session token), recorded as soon as the tab is made.
    /// </summary>
    private static (Type Opened, FieldInfo Tabs) AgentOpenedTabsMembers()
    {
        _ = McpSessionStateMembers();
        var opened = Reflect.FindType("ServiceStudio.Mcp.Apps.AgentOpenedTabs", "ServiceStudio.Mcp");
        return (opened, opened.GetField("openerOfTab", BindingFlags.NonPublic | BindingFlags.Instance)
            ?? throw new BridgeException("AgentOpenedTabs.openerOfTab is missing"));
    }

    /// <summary>The tabIds of the tabs Service Studio's own openModule opened; empty before its server starts.</summary>
    private static HashSet<string> AgentOpenedTabIds()
    {
        var (hostType, appField, _) = McpSessionStateMembers();
        var (openedType, tabsField) = AgentOpenedTabsMembers();
        var host = hostType.GetProperty("Current", BindingFlags.Public | BindingFlags.Static)?.GetValue(null);
        if (host == null || appField.GetValue(host) is not { } app || Reflect.TryGet(app, "Services") is not IServiceProvider services
            || services.GetService(openedType) is not { } opened)
        {
            return [];
        }

        return tabsField.GetValue(opened) is IDictionary tabs
            ? tabs.Keys.Cast<object>().Select(k => k.ToString()).OfType<string>().ToHashSet(StringComparer.OrdinalIgnoreCase)
            : [];
    }

    /// <summary>
    /// Every couple of seconds, brings forward a tab Service Studio's own openModule opened that holds
    /// the missing-dependencies prompt, and has the dialog watch close it there as its close button
    /// does (as after the bridge's own openModule): Service Studio holds it until the tab is in front,
    /// and its openModule then waits for the user. Other held dialogs are left; closeDialog on the
    /// module brings them forward when asked. It stops for good when this build has no such list.
    /// </summary>
    private static void AgentTabWatch()
    {
        Thread.Sleep(AgentTabPoll);
        try
        {
            _ = (AgentOpenedTabsMembers(), TabSelectionMembers());
        }
        catch (Exception ex)
        {
            Log.Info($"Not watching the tabs Service Studio's own openModule opens: {Reflect.Unwrap(ex).Message}");
            return;
        }

        string? lastProblem = null;
        while (true)
        {
            try
            {
                SurfaceAgentTabPrompt();
                lastProblem = null;
            }
            catch (Exception ex)
            {
                var problem = Reflect.Unwrap(ex).Message;
                if (problem != lastProblem)
                {
                    Log.Info($"Watching the tabs Service Studio's own openModule opened: {problem}");
                    lastProblem = problem;
                }
            }

            Thread.Sleep(AgentTabPoll);
        }
    }

    /// <summary>One look: brings forward at most one tab, when the tab gate is free.</summary>
    private static void SurfaceAgentTabPrompt()
    {
        var ids = AgentOpenedTabIds();
        if (ids.Count == 0)
        {
            return;
        }

        var found = OnUiThread(() =>
        {
            var (title, _) = MissingDependenciesPrompt();
            foreach (var tab in Aggregators())
            {
                if (TabId(tab) is not { } id || !ids.Contains(id)
                    || Reflect.TryGet(Reflect.TryGet(tab, "OwnerESpace"), "Name") is not string name || Opening.ContainsKey(name))
                {
                    continue;
                }

                foreach (var (presenter, held) in HeldDialogs(tab))
                {
                    var times = Surfaced.GetOrCreateValue(presenter);
                    if (Squash(held) == Squash(title) && times.Value < MaxPromptSurfacings)
                    {
                        return (Tab: tab, Name: name, Key: Reflect.TryGet(Reflect.TryGet(tab, "OwnerESpace"), "Key")?.ToString(), Times: times, Title: held);
                    }
                }
            }

            return default;
        });
        if (found.Tab == null)
        {
            return;
        }

        // Not while the bridge opens or closes another tab, nor before the windows have settled from it.
        using var lease = TryTabChange();
        if (lease == null)
        {
            return;
        }

        OnUiThread(() =>
        {
            BringTabForward(found.Tab);
            return 0;
        });
        lease.Changed = true;
        found.Times.Value++;
        Log.Info($"Brought {found.Name}'s tab to the front ({found.Times.Value} of {MaxPromptSurfacings} times): Service Studio's own openModule opened it, "
            + $"and it held the \"{found.Title}\" prompt until the tab was in front");
        WatchForMissingDependencies(found.Name, null, found.Key, promptOnly: true);
    }
}
