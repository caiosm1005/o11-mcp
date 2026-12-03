using System.Reflection;

namespace ServiceStudioBridge;

/// <summary>
/// Closing a dialog that blocks a tab, as its close button does. A Service Studio message closed
/// that way gives the message's own Cancel answer (MessageDefinition.CancelButton), so the bridge
/// reads that answer from Service Studio's catalogue first and closes only messages where it commits
/// nothing: information (only OK, Close, Help or Submit Feedback buttons), a question whose Cancel
/// answer is Cancel or Close, or the reference check's missing-dependencies prompt, whose close is
/// "not now". Every other window is left for the user. A dialog Service Studio holds for a tab until
/// it's in front is brought to show first, by selecting the tab.
/// </summary>
internal static partial class Studio
{
    private sealed record DialogCandidate(object Window, string Title, string? Module, Message? Message, string? Left);

    private sealed record CloseVerdict(string? Answer, string Type, string? Left);

    private static Dictionary<string, object>? messageCatalogue;
    private static Dictionary<string, object>? messageCatalogueById;

    /// <summary>The MessageDefinition fields closeDialog reads, and the message catalogues, for status to check without a dialog.</summary>
    private static void CloseDialogMembers()
    {
        DialogMembers();
        var definition = Reflect.FindType("OutSystems.RuntimeCommon.MessageDefinition", "OutSystems.RuntimeCommon");
        _ = (definition.GetField("Buttons"), definition.GetField("CancelButton"), definition.GetField("Type")) is ({ }, { }, { })
            ? 0 : throw new BridgeException("MessageDefinition.Buttons, CancelButton or Type is missing");
        _ = MessageCatalogue();
    }

    /// <summary>
    /// Every entry of the message catalogues loaded in Service Studio (the MessageId subclasses of its
    /// assemblies: PresenterMessageId, ServerCommunicationsMessageId, …), by catalogue key.
    /// </summary>
    private static Dictionary<string, object> MessageCatalogue()
    {
        if (messageCatalogue != null)
        {
            return messageCatalogue;
        }

        var messageId = MessageIdType();
        var entries = new Dictionary<string, object>(StringComparer.Ordinal);
        foreach (var assembly in AppDomain.CurrentDomain.GetAssemblies().Where(a => !a.IsDynamic
                     && (a.GetName().Name ?? string.Empty) is var name
                     && (name.StartsWith("ServiceStudio", StringComparison.Ordinal) || name.StartsWith("OutSystems", StringComparison.Ordinal))))
        {
            Type[] types;
            try
            {
                types = assembly.GetTypes();
            }
            catch (ReflectionTypeLoadException ex)
            {
                types = ex.Types.Where(t => t != null).Select(t => t!).ToArray();
            }

            foreach (var catalogue in types.Where(t => t.IsClass && messageId.IsAssignableFrom(t)))
            {
                foreach (var field in catalogue.GetFields(BindingFlags.Public | BindingFlags.Static).Where(f => messageId.IsAssignableFrom(f.FieldType)))
                {
                    try
                    {
                        if (field.GetValue(null) is { } id && Reflect.TryGet(id, "IdInResourceBaseName") is string { Length: > 0 } key)
                        {
                            entries.TryAdd(key, id);
                        }
                    }
                    catch (Exception ex)
                    {
                        Log.Info($"Couldn't read message {catalogue.Name}.{field.Name}: {Reflect.Unwrap(ex).Message}");
                    }
                }
            }
        }

        return entries.Count > 0 ? messageCatalogue = entries : throw new BridgeException("Service Studio's message catalogues gave no entries");
    }

    /// <summary>
    /// The catalogue definition of a shown message, by the id it carries (as MessageIdTexts reads
    /// them): the entry with that key, or else the entry whose definition has that id, which the first
    /// such lookup indexes. Null when no catalogue has it.
    /// </summary>
    private static object? MessageDefinitionById(string id)
    {
        var catalogue = MessageCatalogue();
        if (catalogue.TryGetValue(id, out var entry))
        {
            return MessageDefinitionOf(entry);
        }

        if (messageCatalogueById == null)
        {
            var byId = new Dictionary<string, object>(StringComparer.Ordinal);
            foreach (var other in catalogue.Values)
            {
                try
                {
                    if (Reflect.TryGet(MessageDefinitionOf(other), "Id") is string { Length: > 0 } otherId)
                    {
                        byId.TryAdd(otherId, other);
                    }
                }
                catch (Exception)
                {
                    // An entry Service Studio can't build is one no dialog shows.
                }
            }

            messageCatalogueById = byId;
        }

        return messageCatalogueById.TryGetValue(id, out var found) ? MessageDefinitionOf(found) : null;
    }

    /// <summary>What closing a message answers, from its definition, and whether that commits nothing.</summary>
    private static CloseVerdict Verdict(object definition)
    {
        var type = definition.GetType();
        var buttons = Reflect.Enumerate(type.GetField("Buttons")?.GetValue(definition))
            .Select(b => (Type: Reflect.TryGet(b, "Type")?.ToString() ?? "None", Caption: (Reflect.TryGet(b, "Caption") as string)?.Replace("_", string.Empty)))
            .ToList();
        var cancel = type.GetField("CancelButton")?.GetValue(definition)?.ToString() ?? "None";
        var kind = type.GetField("Type")?.GetValue(definition)?.ToString() ?? "Unknown";
        string Caption(string button) => buttons.FirstOrDefault(b => b.Type == button).Caption is { Length: > 0 } caption ? caption : button;
        string[] information = ["Ok", "Close", "Help", "SubmitFeedback"];
        if (buttons.All(b => information.Contains(b.Type)))
        {
            return new CloseVerdict(cancel == "None" ? "its close button (information only)" : $"{Caption(cancel)} (information only)", kind, null);
        }

        return cancel is "Cancel" or "Close"
            ? new CloseVerdict(Caption(cancel), kind, null)
            : new CloseVerdict(null, kind,
                $"a question ({string.Join(", ", buttons.Select(b => b.Caption ?? b.Type))}) whose close button answers {(cancel == "None" ? "nothing defined" : Caption(cancel))}, "
                + "which may go ahead with something: ask the user to answer it");
    }

    /// <summary>How long closeDialog waits for a held dialog to show once its tab is in front, and for a message that follows one it closed.</summary>
    private static readonly TimeSpan DialogShowWait = TimeSpan.FromSeconds(5);

    /// <summary>How many times closeDialog looks again for a message that follows the ones it closed.</summary>
    private const int MaxCloseRounds = 5;

    /// <summary>
    /// Closes the dialogs that match, as their close button does: the modal dialogs of module's tab,
    /// the visible dialogs titled title, or those of that tab with that title. It closes
    /// Service Studio messages whose close answer commits nothing, records each under AnsweredPrompts,
    /// and lists every other match with why it was left; it fails when none closed. With a module,
    /// it first brings the tab forward when Service Studio holds a dialog for it until it's in front,
    /// so the dialog shows; and after closing, it looks again for a message that follows, a few times.
    /// </summary>
    public static object CloseDialog(string? host, string? module, string? title)
    {
        if (string.IsNullOrWhiteSpace(module) && string.IsNullOrWhiteSpace(title))
        {
            throw new BridgeException("Name the module whose tab has the dialog, or the dialog's title, as status lists them (Tabs, Windows).");
        }

        Connection? connection = null;
        object? tab = null;
        if (!string.IsNullOrWhiteSpace(module))
        {
            (connection, tab, var name) = ResolveOpenModule(host, module);
            if (tab == null)
            {
                throw NotOpen(module, connection);
            }

            module = name;
        }

        var results = new List<object>();
        var closedAny = false;
        var leftReasons = new List<string>();
        var broughtForward = false;
        var seen = new HashSet<object>(ReferenceEqualityComparer.Instance);
        for (var round = 0; round < MaxCloseRounds; round++)
        {
            if (tab != null && SurfaceHeldDialogs(tab, module!))
            {
                broughtForward = true;
            }

            var (closed, left, outcomes) = CloseRound(tab, module, title, seen);
            results.AddRange(outcomes);
            leftReasons.AddRange(left);
            closedAny |= closed > 0;
            if (closed == 0 || tab == null)
            {
                break;
            }

            // A message can follow the one closed, shown or held: give it a moment to come.
            if (!WaitFor(() => OnUiThread(() => VisibleTabDialogs(tab).Any(w => !seen.Contains(w)) || TryHeldTitles(tab)?.Count > 0), DialogShowWait))
            {
                break;
            }
        }

        if (!closedAny)
        {
            if (leftReasons.Count > 0)
            {
                throw new BridgeException("No dialog closed: " + string.Join("; ", leftReasons) + ".");
            }

            var where = tab != null ? $"in {module}'s tab" : "in Service Studio";
            throw new BridgeException($"No dialog {(string.IsNullOrWhiteSpace(title) ? string.Empty : $"titled \"{title}\" ")}is open {where}"
                + (broughtForward ? ", even with its tab brought to the front" : string.Empty)
                + ": status lists the open ones (Tabs, Windows). A tab busy with no dialog is running something: wait for it.");
        }

        var busy = tab != null ? StillBusy([ProbeTab(tab)])[0] : null;
        var held = tab != null ? OnUiThread(() => TryHeldTitles(tab)) : null;
        var result = new
        {
            Dialogs = results,
            BroughtForward = broughtForward ? $"{module}'s tab, so the dialogs Service Studio held for it showed" : null,
            Busy = busy,
            Held = held is { Count: > 0 } ? held : null,
            Note = busy is true
                ? "The tab is still busy: something else runs there or waits on a dialog (status lists them under Tabs and Windows). Call status before retrying what the dialog stopped."
                : "Call status before retrying what the dialog stopped, in case another message followed.",
        };
        return connection != null ? Scoped(connection, result) : result;
    }

    /// <summary>A tab's visible modal dialogs (call on the UI thread).</summary>
    private static List<object> VisibleTabDialogs(object tab) =>
        TabDialogs(tab, modal: true).Where(w => Reflect.TryGet(w, "IsVisible") is true).ToList();

    /// <summary>Waits until the check holds, or the time is up; says whether it held.</summary>
    private static bool WaitFor(Func<bool> check, TimeSpan wait)
    {
        var deadline = DateTime.UtcNow + wait;
        while (true)
        {
            if (check())
            {
                return true;
            }

            if (DateTime.UtcNow >= deadline)
            {
                return false;
            }

            Thread.Sleep(250);
        }
    }

    /// <summary>
    /// When Service Studio holds a dialog for the tab until it's in front (or, where the bridge
    /// can't read that, the tab is busy with no dialog showing), brings the tab forward and waits
    /// for the dialog to show; says whether it brought the tab forward.
    /// </summary>
    private static bool SurfaceHeldDialogs(object tab, string module)
    {
        var held = OnUiThread(() => TryHeldTitles(tab));
        if (held is { Count: 0 } || (held == null && !IsHeld(tab)))
        {
            return false;
        }

        using (var lease = TabChange($"Bringing {module}'s tab forward"))
        {
            OnUiThread(() =>
            {
                BringTabForward(tab);
                return 0;
            });
            lease.Changed = true;
        }

        Log.Info($"closeDialog brought {module}'s tab to the front, where Service Studio held {(held == null ? "a dialog" : string.Join(", ", held.Select(h => $"\"{h}\"")))}");
        WaitFor(() => OnUiThread(() => VisibleTabDialogs(tab).Count > 0), DialogShowWait);
        return true;
    }

    /// <summary>
    /// One pass of closeDialog: closes the matching dialogs whose close answer commits nothing; returns
    /// how many closed, why each other one was left, and what happened to each.
    /// </summary>
    private static (int Closed, List<string> Left, List<object> Outcomes) CloseRound(object? tab, string? module, string? title, HashSet<object> seen)
    {
        var candidates = OnUiThread(() =>
        {
            var owners = TryDialogOwners();
            // A tab's modal dialogs are the ones that block it, and the ones status lists under Tabs.
            var windows = tab != null ? TabDialogs(tab, modal: true) : Windows().Where(IsDialog);
            // A window an earlier round left (or closed) is reported once.
            return windows
                .Where(w => Reflect.TryGet(w, "IsVisible") is true && seen.Add(w))
                .Select(w => (Window: w, Title: WindowTitle(w)))
                .Where(w => string.IsNullOrWhiteSpace(title) || string.Equals(Squash(w.Title), Squash(title), StringComparison.OrdinalIgnoreCase))
                .Select(w =>
                {
                    var owner = tab != null ? module : owners.GetValueOrDefault(w.Window);
                    if (IsMessageDialog(w.Window))
                    {
                        return new DialogCandidate(w.Window, w.Title, owner, null,
                            "Service Studio's native message window, whose close answer the bridge can't read: ask the user to answer it");
                    }

                    if (ProgressModules(w.Window).Count > 0)
                    {
                        return new DialogCandidate(w.Window, w.Title, owner, null,
                            "a progress window: an operation is running; wait for it, or ask the user to cancel it");
                    }

                    return MessageOf(w.Window) is { } message
                        ? new DialogCandidate(w.Window, w.Title, owner, message, null)
                        : new DialogCandidate(w.Window, w.Title, owner, null,
                            "not one of Service Studio's messages (a window such as Manage Dependencies): ask the user to close it");
                })
                .ToList();
        });

        // The definitions come from Service Studio's catalogues, off the UI thread: the first lookup reads them all.
        var prompt = MissingDependenciesIds();
        var verdicts = candidates.Select(c =>
        {
            if (c.Left != null || c.Message == null)
            {
                return new CloseVerdict(null, "Unknown", c.Left);
            }

            // The reference check's prompt: closing it is "not now", as the open watch answers it.
            if (c.Message.Id != null && prompt.Contains(c.Message.Id))
            {
                return new CloseVerdict("not now (its close button: Manage Dependencies doesn't open)", c.Message.Type, null);
            }

            if (string.IsNullOrEmpty(c.Message.Id) || MessageDefinitionById(c.Message.Id) is not { } definition)
            {
                return new CloseVerdict(null, c.Message.Type,
                    $"a message ({c.Message.Id ?? "no id"}) none of Service Studio's catalogues has, so the bridge can't tell what closing it answers: ask the user to answer it");
            }

            return Verdict(definition);
        }).ToList();

        var closed = OnUiThread(() => candidates.Select((c, i) =>
        {
            if (verdicts[i].Answer == null || Reflect.TryGet(c.Window, "IsVisible") is not true)
            {
                return false;
            }

            Reflect.Call(c.Window, "Close");
            return true;
        }).ToList());

        var left = new List<string>();
        var outcomes = candidates.Select((c, i) =>
        {
            var text = c.Message?.Text is { Length: > 300 } full ? full[..300] + "…" : c.Message?.Text;
            var reason = closed[i] ? null : verdicts[i].Left ?? (verdicts[i].Answer != null ? "it had closed already" : null);
            if (closed[i])
            {
                Log.Info($"closeDialog closed \"{c.Title}\" ({c.Message?.Id}, {verdicts[i].Type}) in {c.Module ?? "no tab"}'s tab, answering {verdicts[i].Answer}: {c.Message?.Text}");
                Remember(c.Title, c.Module != null ? [c.Module] : [],
                    $"Closed by closeDialog as its close button does, answering {verdicts[i].Answer}. {verdicts[i].Type}: {text}");
            }
            else
            {
                left.Add($"\"{c.Title}\" is {reason ?? "already closed"}");
            }

            return (object)new
            {
                c.Title,
                Module = c.Module,
                MessageId = c.Message?.Id,
                Type = c.Message != null ? verdicts[i].Type : null,
                Text = text,
                Status = closed[i] ? "closed" : "left",
                Answer = closed[i] ? verdicts[i].Answer : null,
                Reason = reason,
            };
        }).ToList();
        return (closed.Count(c => c), left, outcomes);
    }
}
