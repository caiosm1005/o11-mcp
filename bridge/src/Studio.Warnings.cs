using System.Reflection;

namespace ServiceStudioBridge;

/// <summary>
/// TrueChange warnings the developer hid (Hide Warning, in the TrueChange tab). Service Studio's own
/// getValidationMessages returns them like any other, with nothing saying they're hidden. A hidden
/// warning is a flag on Service Studio's verify message (VerifyMessage.IsHidden), saved with the
/// module; Service Studio's HideWarning command flips it as one undoable change, and a later check
/// of the module keeps it while the same warning is raised on the same element. The flag set through
/// applyModelApiCode doesn't reach the open module: omlMerge copies hidden warnings only onto the
/// elements it creates.
/// </summary>
internal static partial class Studio
{
    private sealed record WarningApi(
        MethodInfo Verify,
        PropertyInfo IsHidden,
        PropertyInfo Identifier,
        MethodInfo Owner,
        PropertyInfo Key,
        PropertyInfo DisplayName,
        PropertyInfo Parent,
        MethodInfo Interface,
        object Hide,
        MethodInfo AppliesTo,
        MethodInfo CanExecute,
        MethodInfo Execute);

    /// <summary>One TrueChange warning, with the fields Service Studio's getValidationMessages gives it.</summary>
    private sealed record TrueChangeWarning(object Message, string Id, string Text, string Detail, string OwnerKey, string OwnerPath, string OwnerType, bool Hidden, bool Hideable);

    private static WarningApi? warningApi;

    /// <summary>The public Service Studio members getWarnings and hideWarning read and call.</summary>
    private static WarningApi WarningMembers()
    {
        if (warningApi != null)
        {
            return warningApi;
        }

        var message = Reflect.FindType("ServiceStudio.Verify.VerifyMessage", "ServiceStudio.Framework");
        PropertyInfo MessageProperty(string name, bool write = false) =>
            message.GetProperty(name, BindingFlags.Public | BindingFlags.Instance) is { CanRead: true } p && (!write || p.CanWrite)
                ? p
                : throw new BridgeException($"VerifyMessage.{name} is missing{(write ? " or read-only" : string.Empty)}");
        foreach (var name in new[] { "Id", "Type", "MessageDefinition" })
        {
            _ = MessageProperty(name);
        }

        var identifier = MessageProperty("ObjectIdentifier");

        // getValidationMessages' owner fields, worked out the same way: the owner's key as text, and
        // its path and Model API interface through the Model API's parent.
        var element = Reflect.FindType("ServiceStudio.Model.AbstractObject", "ServiceStudio.Framework");
        PropertyInfo ElementProperty(string name) =>
            element.GetProperty(name, BindingFlags.Public | BindingFlags.Instance) ?? throw new BridgeException($"AbstractObject.{name} is missing");
        var signature = Reflect.FindType("OutSystems.Model.IObjectSignature", "OutSystems.Model.V1");

        // Service Studio's own Hide Warning (the TrueChange tab's context menu): it decides which
        // messages can be hidden, and runs as one of its undoable commands.
        var hideType = Reflect.FindType("ServiceStudio.Presenter.Commands.HelpCommands+HideWarning", "ServiceStudio.Presenter");
        var hide = hideType.GetField("Instance", BindingFlags.Public | BindingFlags.Static | BindingFlags.FlattenHierarchy)?.GetValue(null)
            ?? throw new BridgeException("HideWarning.Instance is missing");
        MethodInfo Command(string name) =>
            hideType.GetMethods(BindingFlags.Public | BindingFlags.Instance)
                .SingleOrDefault(m => m.Name == name && m.GetParameters() is { Length: 2 } p && p[0].ParameterType.Name == "ICommandTarget")
            ?? throw new BridgeException($"HideWarning.{name}(target, presenter) is missing");

        return warningApi = new WarningApi(
            Reflect.FindType("ServiceStudio.Model.ESpace", "ServiceStudio.Framework").GetMethod("Verify", Type.EmptyTypes)
                ?? throw new BridgeException("ESpace.Verify is missing"),
            MessageProperty("IsHidden", write: true),
            identifier,
            identifier.PropertyType.GetMethod("TryGetAbstractObject", Type.EmptyTypes) ?? throw new BridgeException("AbstractObjectIdentifier.TryGetAbstractObject is missing"),
            ElementProperty("Key"),
            ElementProperty("DisplayName"),
            signature.GetProperty("Parent") ?? throw new BridgeException("the Model API's IObjectSignature.Parent is missing"),
            signature.GetMethod("GetInterface", Type.EmptyTypes) ?? throw new BridgeException("the Model API's IObjectSignature.GetInterface is missing"),
            hide,
            Command("AppliesTo"),
            Command("CanExecute"),
            Command("Execute"));
    }

    /// <summary>
    /// The module's warnings (call in the tab's context), as Service Studio's Model API types them
    /// for getValidationMessages: Warning, DevWarn and Question messages. Each one's owner key, path
    /// and type are worked out as getValidationMessages does, so its rows match these.
    /// </summary>
    private static List<TrueChangeWarning> ReadWarnings(object tab, object eSpace)
    {
        var api = WarningMembers();
        var warnings = new List<TrueChangeWarning>();
        foreach (var message in Reflect.Enumerate(api.Verify.Invoke(eSpace, null)))
        {
            if (Reflect.Get(message, "Type")?.ToString() is not ("Warning" or "DevWarn" or "Question"))
            {
                continue;
            }

            var definition = Reflect.Get(message, "MessageDefinition");
            var owner = api.Identifier.GetValue(message) is { } id ? api.Owner.Invoke(id, null) : null;
            var path = new List<string>();
            for (var node = owner; node != null && path.Count < 100; node = api.Parent.DeclaringType!.IsInstanceOfType(node) ? api.Parent.GetValue(node) : null)
            {
                path.Insert(0, Reflect.TryGet(node, "DisplayName") as string ?? string.Empty);
            }

            warnings.Add(new TrueChangeWarning(
                message,
                Reflect.Get(message, "Id") as string ?? string.Empty,
                Reflect.TryGet(definition, "Message") as string ?? string.Empty,
                Reflect.TryGet(definition, "Detail") as string ?? string.Empty,
                owner == null ? string.Empty : api.Key.GetValue(owner)?.ToString() ?? string.Empty,
                owner == null ? string.Empty : "/" + string.Join("/", path.Skip(1)),
                owner == null ? string.Empty : (api.Interface.Invoke(owner, null) as Type)?.Name ?? string.Empty,
                api.IsHidden.GetValue(message) is true,
                api.AppliesTo.Invoke(api.Hide, [message, tab]) is true && api.CanExecute.Invoke(api.Hide, [message, tab]) is true));
        }

        return warnings;
    }

    private static object WarningRow(TrueChangeWarning w) => new
    {
        w.Id,
        Message = w.Text,
        w.Detail,
        w.OwnerKey,
        w.OwnerPath,
        w.OwnerType,
        w.Hidden,
        w.Hideable,
    };

    /// <summary>
    /// The warnings of a module open in Service Studio, each saying whether the developer hid it,
    /// read from the open module (with an edit session open, not its working copy).
    /// </summary>
    public static object GetWarnings(string? host, string module, string? hidden)
    {
        var filter = (hidden ?? "include").ToLowerInvariant() switch
        {
            "include" or "all" => (bool?)null,
            "exclude" => false,
            "only" => true,
            _ => throw new ArgumentException("hidden is include (the default), exclude or only."),
        };

        var (connection, tab, name) = ResolveOpenModule(host, module);
        if (tab == null)
        {
            throw NotOpen(module, connection);
        }

        module = name;
        var eSpace = Reflect.Get(tab, "OwnerESpace") ?? throw new BridgeException($"Service Studio's tab for {module} has no module loaded yet.");
        List<TrueChangeWarning> warnings = [];
        InContext(tab, $"Reading {module}'s warnings", () => warnings = ReadWarnings(tab, eSpace), wait: true);

        var session = McpSession(eSpace, out _) is { Open: true } or { Unmerged: true };
        return Scoped(connection, new
        {
            Module = module,
            TabId = TabId(tab),
            Count = warnings.Count,
            Hidden = warnings.Count(w => w.Hidden),
            Warnings = warnings.Where(w => filter == null || w.Hidden == filter).Select(WarningRow).ToList(),
            Note = session
                ? "Read from the module open in Service Studio. Service Studio's MCP server has an edit session (or unmerged changes) on it, and "
                    + "getValidationMessages reads that working copy: a warning only there isn't listed here until it's merged."
                : null,
        });
    }

    /// <summary>
    /// Hides a warning of a module open in Service Studio, or shows a hidden one again, as Hide
    /// Warning in the TrueChange tab does: one undoable change per warning, and the module unsaved.
    /// The warning is the one on the element ownerKey names with that id (and that message text, when
    /// several there share the id). Service Studio hides warnings only, and not every warning.
    /// </summary>
    public static object HideWarning(string? host, string module, string ownerKey, string id, string? message, bool hidden)
    {
        var (connection, tab, name) = ResolveOpenModule(host, module);
        if (tab == null)
        {
            throw NotOpen(module, connection);
        }

        module = name;
        var eSpace = Reflect.Get(tab, "OwnerESpace") ?? throw new BridgeException($"Service Studio's tab for {module} has no module loaded yet.");
        var api = WarningMembers();
        // Service Studio's MCP server words some messages a little differently from Service Studio's
        // own catalogue ("never used." against "never used in this module."): a message matches a
        // warning's title or detail, either way round, by letters and digits only.
        static string Letters(string text) => new(text.Where(char.IsLetterOrDigit).Select(char.ToLowerInvariant).ToArray());
        static bool Says(TrueChangeWarning w, string text)
        {
            var wanted = Letters(text);
            return wanted.Length > 0 && new[] { w.Text, w.Detail }.Select(Letters).Any(t => t.Length > 0 && (t.Contains(wanted) || wanted.Contains(t)));
        }

        List<TrueChangeWarning> targets = [];
        List<TrueChangeWarning> after = [];
        InContext(tab, $"{(hidden ? "Hiding" : "Showing")} a warning in {module}", () =>
        {
            var warnings = ReadWarnings(tab, eSpace);
            var onOwner = warnings.Where(w => string.Equals(w.OwnerKey, ownerKey, StringComparison.Ordinal)).ToList();
            if (onOwner.Count == 0)
            {
                throw new BridgeException($"{module} has no warning on the element with key {ownerKey}: getWarnings lists the current ones, with their ownerKey "
                    + "(the module's warnings change as it does).");
            }

            var matching = onOwner.Where(w => string.Equals(w.Id, id, StringComparison.Ordinal) && (message == null || Says(w, message))).ToList();
            if (matching.Count == 0)
            {
                throw new BridgeException($"{onOwner[0].OwnerPath} in {module} has no warning with id {id}{(message == null ? string.Empty : " that says that")}. "
                    + "Its warnings: " + string.Join("; ", onOwner.Select(w => $"{w.Id}: \"{w.Detail}\"")) + ".");
            }

            // Identical warnings on one element are one to the developer: they hide together.
            if (matching.Select(w => Letters(w.Text + w.Detail)).Distinct().Count() > 1)
            {
                throw new BridgeException($"{onOwner[0].OwnerPath} in {module} has {matching.Count} warnings with id {id}{(message == null ? string.Empty : " that say that")}: "
                    + "pass message, the text of the one to change. They say: " + string.Join("; ", matching.Select(w => $"\"{w.Detail}\"")) + ".");
            }

            if (matching.FirstOrDefault(w => !w.Hideable) is { } fixedWarning)
            {
                throw new BridgeException($"Service Studio doesn't let this warning be hidden (\"{fixedWarning.Text}\"): it hides warnings, but not one about a "
                    + "feature this environment or module kind doesn't allow, nor one in a module open read-only.");
            }

            targets = matching;
            foreach (var w in matching.Where(w => w.Hidden != hidden))
            {
                api.Execute.Invoke(api.Hide, [w.Message, tab]);
            }

            after = matching.Select(w => w with { Hidden = api.IsHidden.GetValue(w.Message) is true }).ToList();
        }, wait: true);

        if (after.Any(w => w.Hidden != hidden))
        {
            throw new BridgeException($"Service Studio took the change, but the warning still reads {(hidden ? "shown" : "hidden")}: "
                + $"{(hidden ? "hide" : "show")} it in the TrueChange tab (its context menu).");
        }

        var changed = targets.Count(w => w.Hidden != hidden);
        var session = McpSession(eSpace, out _) is { Open: true } or { Unmerged: true };
        return Scoped(connection, new
        {
            Module = module,
            Warnings = after.Select(WarningRow).ToList(),
            Status = changed > 0 ? "changed" : "unchanged",
            Note = changed == 0
                ? $"Nothing changed: the warning was {(hidden ? "hidden" : "shown")} already."
                : $"{(hidden ? "Hidden" : "Shown")} in the open module, unsaved, as {(changed == 1 ? "one undoable change" : $"{changed} undoable changes")}: "
                    + "the module keeps it once it's saved or published. Service Studio keeps a hidden warning while the same warning is raised on the "
                    + "same element; a new one, or one on an element that's replaced, shows."
                    + (session
                        ? " Service Studio's MCP server has an edit session on the module: getValidationMessages reads its working copy, which doesn't "
                            + "have the change, and omlMerge leaves it in the open module except on elements the merge creates."
                        : string.Empty),
        });
    }
}
