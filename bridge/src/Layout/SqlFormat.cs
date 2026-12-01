using System;
using System.Collections.Generic;
using System.Linq;
using System.Text;

// Formats the statement of a SQL node, as layoutFlows does for every SQL node in a flow: only the
// whitespace between tokens changes, never a literal, a name or a comment's text. How it lays a
// statement out: bridge/LAYOUT.md § SQL.
#nullable disable
namespace ServiceStudioBridge.Layout
{
    public static class SqlFormat
    {
        private const int GUTTER = 12;                 // a clause's keyword padded to this, its content after it
        private const int STEP = 4;                    // a group's or a subquery's content, further in

        private enum Kind { Word, Number, Text, Name, Op, Open, Close, Comma, Dot, Semi, Comment }

        private sealed class Token
        {
            public Kind Kind;
            public string Value;
            public int Lines;                          // line breaks in the source before it
            public int Start, End;                     // where it is in the source
        }

        /// <summary>
        /// The statement laid out, its lines joined by newline; text itself when it can't be taken
        /// apart safely (an unknown character, an unterminated literal or comment, a begin … end
        /// block). A statement of another kind than select, with, insert, update or delete is kept
        /// as written.
        /// </summary>
        public static string Format(string text, string newline)
        {
            if (string.IsNullOrWhiteSpace(text)) return text;
            var tokens = Tokenize(text);
            if (tokens == null || tokens.Count == 0) return text;
            if (tokens.Any(t => Is(t, "begin"))) return text;
            var lines = new List<string>();
            var statement = new List<Token>();
            for (var i = 0; i <= tokens.Count; i++)
            {
                if (i < tokens.Count && tokens[i].Kind != Kind.Semi) { statement.Add(tokens[i]); continue; }
                var semi = i < tokens.Count ? tokens[i] : null;
                // A comment after the semicolon on its line belongs to this statement's last line.
                var trailing = new List<Token>();
                while (semi != null && i + 1 < tokens.Count && tokens[i + 1].Kind == Kind.Comment && tokens[i + 1].Lines == 0) trailing.Add(tokens[++i]);
                if (statement.Count == 0 && semi == null) break;
                if (statement.Count == 0) return text;                       // ";;"
                if (lines.Count > 0 && statement[0].Lines >= 2) lines.Add("");
                if (!Statement(statement, 0, lines, text)) return text;
                if (semi != null) lines[lines.Count - 1] += ";";
                foreach (var c in trailing) lines[lines.Count - 1] += " " + c.Value;
                statement = new List<Token>();
            }
            // A literal or a statement kept as written keeps its own line breaks.
            var result = string.Join(newline, lines);
            // Only the whitespace between tokens may change.
            var again = Tokenize(result);
            if (again == null || again.Count != tokens.Count) return text;
            for (var i = 0; i < tokens.Count; i++) if (again[i].Kind != tokens[i].Kind || again[i].Value != tokens[i].Value) return text;
            return result;
        }

        // ---- Tokens ---------------------------------------------------------------------

        private static bool WordChar(char c) => char.IsLetterOrDigit(c) || c == '_' || c == '@' || c == '#' || c == '$';

        private static List<Token> Tokenize(string s)
        {
            var tokens = new List<Token>();
            var lines = 0;
            for (var i = 0; i < s.Length;)
            {
                var c = s[i];
                if (c == '\n') { lines++; i++; continue; }
                if (char.IsWhiteSpace(c)) { i++; continue; }
                var start = i;
                Kind kind;
                if (c == '\'' || (c == 'N' || c == 'n') && i + 1 < s.Length && s[i + 1] == '\'')
                {
                    i = s[i] == '\'' ? i + 1 : i + 2;
                    while (true)
                    {
                        if (i >= s.Length) return null;
                        if (s[i] == '\'') { if (i + 1 < s.Length && s[i + 1] == '\'') { i += 2; continue; } i++; break; }
                        i++;
                    }
                    kind = Kind.Text;
                }
                else if (c == '[' || c == '"' || c == '{')
                {
                    var close = c == '[' ? ']' : c == '"' ? '"' : '}';
                    i++;
                    while (true)
                    {
                        if (i >= s.Length || s[i] == '\n') return null;
                        if (s[i] == close) { if (close != '}' && i + 1 < s.Length && s[i + 1] == close) { i += 2; continue; } i++; break; }
                        i++;
                    }
                    kind = Kind.Name;
                }
                else if (c == '-' && i + 1 < s.Length && s[i + 1] == '-')
                {
                    while (i < s.Length && s[i] != '\n' && s[i] != '\r') i++;
                    kind = Kind.Comment;
                }
                else if (c == '/' && i + 1 < s.Length && s[i + 1] == '*')
                {
                    var end = s.IndexOf("*/", i + 2, StringComparison.Ordinal);
                    if (end < 0 || s.IndexOf("/*", i + 2, end - i - 2, StringComparison.Ordinal) >= 0) return null;
                    i = end + 2;
                    kind = Kind.Comment;
                }
                else if (char.IsDigit(c))
                {
                    while (i < s.Length && char.IsDigit(s[i])) i++;
                    if (i + 1 < s.Length && s[i] == '.' && char.IsDigit(s[i + 1])) { i++; while (i < s.Length && char.IsDigit(s[i])) i++; }
                    if (i < s.Length && WordChar(s[i])) return null;
                    kind = Kind.Number;
                }
                else if (WordChar(c))
                {
                    while (i < s.Length && WordChar(s[i])) i++;
                    kind = Kind.Word;
                }
                else if (i + 1 < s.Length && (s.Substring(i, 2) is "<>" or "<=" or ">=" or "!=" or "+=" or "-=" or "*=" or "/=" or "%=" or "!<" or "!>")) { i += 2; kind = Kind.Op; }
                else if ("+-*/%=<>&|^~".IndexOf(c) >= 0) { i++; kind = Kind.Op; }
                else if (c == '(') { i++; kind = Kind.Open; }
                else if (c == ')') { i++; kind = Kind.Close; }
                else if (c == ',') { i++; kind = Kind.Comma; }
                else if (c == '.') { i++; kind = Kind.Dot; }
                else if (c == ';') { i++; kind = Kind.Semi; }
                else return null;
                var value = s.Substring(start, i - start);
                if (kind == Kind.Comment) value = value.TrimEnd();
                tokens.Add(new Token { Kind = kind, Value = value, Lines = lines, Start = start, End = i });
                lines = 0;
            }
            return tokens;
        }

        private static bool Is(Token t, string word) => t != null && t.Kind == Kind.Word && string.Equals(t.Value, word, StringComparison.OrdinalIgnoreCase);

        // Words that take a space before a parenthesis after them, where a function's name takes none.
        private static readonly HashSet<string> keywords = new HashSet<string>(StringComparer.OrdinalIgnoreCase)
        {
            "and", "or", "not", "in", "exists", "as", "on", "values", "top", "over", "using", "when", "then", "else", "case",
            "select", "from", "where", "join", "apply", "into", "with", "by", "between", "like", "is", "all", "any", "some",
            "union", "except", "intersect", "set", "having", "return", "output", "option", "percent", "distinct",
        };

        // ---- Statements -----------------------------------------------------------------

        // The clause keywords at the start of tokens[i], as many words as the clause has; 0 when none.
        private static int Clause(List<Token> t, int i)
        {
            bool W(int k, string w) => i + k < t.Count && Is(t[i + k], w);
            if (W(0, "left") || W(0, "right") || W(0, "full")) return W(1, "join") ? 2 : W(1, "outer") && W(2, "join") ? 3 : 0;
            if (W(0, "inner")) return W(1, "join") ? 2 : 0;
            if (W(0, "cross")) return W(1, "join") || W(1, "apply") ? 2 : 0;
            if (W(0, "outer")) return W(1, "apply") ? 2 : 0;
            if (W(0, "group") || W(0, "order")) return W(1, "by") ? 2 : 0;
            if (W(0, "insert")) return W(1, "into") ? 2 : 1;
            if (W(0, "delete")) return W(1, "from") ? 2 : 1;
            if (W(0, "union")) return W(1, "all") ? 2 : 1;
            foreach (var w in new[] { "select", "from", "where", "having", "join", "values", "set", "update", "offset", "fetch", "option", "output", "into", "for", "intersect", "except" })
                if (W(0, w)) return 1;
            return 0;
        }

        // A statement at indent. One of another kind is copied as written (only at the margin).
        private static bool Statement(List<Token> t, int indent, List<string> lines, string source)
        {
            var at = 0;
            while (at < t.Count && t[at].Kind == Kind.Comment) { Own(t[at], indent, lines, t[at].Lines >= 2); at++; }
            if (at >= t.Count) return true;
            var first = t[at];
            if (Is(first, "with"))
            {
                at = With(t, at, indent, lines);
                if (at < 0) return false;
            }
            else if (!(Is(first, "select") || Is(first, "insert") || Is(first, "update") || Is(first, "delete")))
            {
                if (indent > 0) return false;
                lines.Add(source.Substring(first.Start, t[t.Count - 1].End - first.Start));
                return true;
            }
            // Clauses: each from its keywords at this level to the next clause's.
            var starts = new List<int>();
            for (int i = at, depth = 0, cases = 0; i < t.Count; i++)
            {
                if (t[i].Kind == Kind.Open) depth++;
                else if (t[i].Kind == Kind.Close) depth--;
                else if (Is(t[i], "case")) cases++;
                else if (Is(t[i], "end")) cases--;
                if (depth < 0 || cases < 0) return false;
                var words = depth == 0 && cases == 0 ? Clause(t, i) : 0;
                if (words > 0) { starts.Add(i); i += words - 1; }
            }
            if (starts.Count == 0 || starts[0] != at) return false;
            for (var c = 0; c < starts.Count; c++)
            {
                var s = starts[c];
                var n = Clause(t, s);
                var end = c + 1 < starts.Count ? starts[c + 1] : t.Count;
                // Comments on their own lines before the next clause go before it; one on the
                // clause's last line stays at its end.
                var stop = end;
                while (stop > s + n && t[stop - 1].Kind == Kind.Comment && t[stop - 1].Lines > 0) stop--;
                var last = stop;
                while (last > s + n && t[last - 1].Kind == Kind.Comment && t[last - 1].Lines == 0) last--;
                var head = string.Join(" ", t.Skip(s).Take(n).Select(x => x.Value));
                var body = t.Skip(s + n).Take(last - s - n).ToList();
                if (!Section(head, body, indent, lines)) return false;
                for (var k = last; k < stop; k++) lines[lines.Count - 1] += " " + t[k].Value;
                for (var k = stop; k < end; k++) Own(t[k], indent, lines, t[k].Lines >= 2);
            }
            return true;
        }

        // with Name as ( … ), Name as ( … ): each name on a line of its own, its query between
        // brackets on lines of their own, a level in. Returns where the statement that uses them
        // starts, or -1.
        private static int With(List<Token> t, int at, int indent, List<string> lines)
        {
            var pad = new string(' ', indent);
            at++;
            var lead = "with ";
            while (true)
            {
                var name = new List<Token>();
                while (at < t.Count && !(Is(t[at], "as") && at + 1 < t.Count && t[at + 1].Kind == Kind.Open)) name.Add(t[at++]);
                if (at >= t.Count || name.Count == 0 || name.Any(x => x.Kind == Kind.Comment)) return -1;
                var close = Match(t, at + 1);
                if (close < 0) return -1;
                lines.Add(pad + lead + Inline(name) + " as");
                lines.Add(pad + "(");
                if (!Statement(t.Skip(at + 2).Take(close - at - 2).ToList(), indent + STEP, lines, null)) return -1;
                lines.Add(pad + ")");
                at = close + 1;
                if (at < t.Count && t[at].Kind == Kind.Comma) { lines[lines.Count - 1] += ","; at++; lead = ""; continue; }
                return at;
            }
        }

        // The closing bracket of the one at open; -1 when it has none.
        private static int Match(List<Token> t, int open)
        {
            for (int i = open, depth = 0; i < t.Count; i++)
            {
                if (t[i].Kind == Kind.Open) depth++;
                else if (t[i].Kind == Kind.Close && --depth == 0) return i;
            }
            return -1;
        }

        // A comment on a line of its own at col, after a blank line when blank (the source had one
        // before it, or the rule for conditions asks for one) and lines has some.
        private static void Own(Token c, int col, List<string> lines, bool blank)
        {
            if (blank && lines.Count > 0 && lines[lines.Count - 1].Trim().Length > 0) lines.Add("");
            lines.Add(new string(' ', col) + c.Value);
        }

        // One clause: its keywords padded to the gutter, its content after them.
        private static bool Section(string head, List<Token> body, int indent, List<string> lines)
        {
            var key = head.ToLowerInvariant();
            var pad = new string(' ', indent);
            var lead = pad + (head.Length < GUTTER ? head.PadRight(GUTTER) : head + " ");
            var col = indent + GUTTER;
            if (key == "union" || key == "union all" || key == "intersect" || key == "except")
            {
                if (body.Count > 0) return false;
                lines.Add(pad + head);
                return true;
            }
            if (body.Count == 0) { lines.Add(pad + head); return true; }
            if (body[0].Kind == Kind.Comment) return false;
            switch (key)
            {
                case "select":
                {
                    // distinct, top (n) [percent] [with ties] go on the select's own line, the items
                    // from the next one, all at the gutter.
                    var i = 0;
                    if (Is(body[i], "distinct") || Is(body[i], "all")) i++;
                    if (i < body.Count && Is(body[i], "top"))
                    {
                        i++;
                        if (i < body.Count && body[i].Kind == Kind.Open) { var m = Match(body, i); if (m < 0) return false; i = m + 1; } else i++;
                        if (i < body.Count && Is(body[i], "percent")) i++;
                        if (i + 1 < body.Count && Is(body[i], "with") && Is(body[i + 1], "ties")) i += 2;
                    }
                    if (i == 0) return List(lead, body, col, lines);
                    var prefix = Inline(body.Take(i).ToList());
                    if (prefix == null || i >= body.Count) return false;
                    lines.Add(pad + head + " " + prefix);
                    return List(new string(' ', col), body.Skip(i).ToList(), col, lines);
                }
                case "set":
                case "from":
                    return List(lead, body, col, lines);
                case "values":
                    return List(lead, body, col, lines);
                case "where":
                case "having":
                    return Conditions(lead, body, col, lines);
                case "insert":
                case "insert into":
                {
                    // The table, then its column list after a space.
                    var open = body.FindIndex(x => x.Kind == Kind.Open);
                    if (open > 0 && Match(body, open) == body.Count - 1)
                    {
                        var table = Inline(body.Take(open).ToList()); var columns = Inline(body.Skip(open).ToList());
                        if (table == null || columns == null) return false;
                        lines.Add(lead + table + " " + columns);
                        return true;
                    }
                    return Run(lead, body, col, lines);
                }
                default:
                    if (key.EndsWith("join") || key.EndsWith("apply")) return Join(lead, body, col, indent, lines);
                    // group by, order by, insert into, update, delete, offset, fetch, option, …: along the line.
                    return Run(lead, body, col, lines);
            }
        }

        // Items split at the commas of this level, one per line at col, the comma at the end of
        // each but the last; the first after lead.
        private static bool List(string lead, List<Token> body, int col, List<string> lines)
        {
            var items = Split(body, x => x.Kind == Kind.Comma);
            if (items == null) return false;
            for (var k = 0; k < items.Count; k++)
            {
                var item = items[k].Parts;
                // Comments on their own lines before the item; one after the comma before it ends the line before.
                var j = 0;
                while (j < item.Count && item[j].Kind == Kind.Comment)
                {
                    if (k == 0) return false;
                    if (item[j].Lines == 0) lines[lines.Count - 1] += " " + item[j].Value; else Own(item[j], col, lines, item[j].Lines >= 2);
                    j++;
                }
                var rest = item.Skip(j).ToList();
                if (rest.Count == 0) return false;
                if (!Run(k == 0 ? lead : new string(' ', col), rest, col, lines)) return false;
                if (k + 1 < items.Count) lines[lines.Count - 1] += ",";
            }
            return true;
        }

        // Conditions split at the and/or of this level (not a between's and, nor inside a case),
        // one per line at col, the operator at the end of each but the last; the first after lead.
        // A group on its own (or after not) opens and closes on lines of its own, its conditions
        // a level in. A comment on its own line before a condition goes before it, after a blank
        // line unless it is the first inside a group.
        private static bool Conditions(string lead, List<Token> body, int col, List<string> lines)
        {
            var items = SplitConditions(body);
            if (items == null) return false;
            for (var k = 0; k < items.Count; k++)
            {
                var item = items[k].Parts;
                var j = 0;
                while (j < item.Count && item[j].Kind == Kind.Comment)
                {
                    if (k == 0 && lead.Trim().Length > 0) return false;
                    if (item[j].Lines == 0 && k > 0) lines[lines.Count - 1] += " " + item[j].Value;
                    else Own(item[j], col, lines, k > 0 && (j == 0 || item[j - 1].Lines == 0));
                    j++;
                }
                var rest = item.Skip(j).ToList();
                if (rest.Count == 0) return false;
                var start = k == 0 && lead.Trim().Length > 0 ? lead : new string(' ', col);
                if (!Condition(start, rest, col, lines)) return false;
                if (items[k].Op != null) lines[lines.Count - 1] += " " + items[k].Op.Value;
            }
            return true;
        }

        // A bracket that is the whole condition (after a not), holding conditions rather than a query.
        private static bool Group(List<Token> rest)
        {
            var not = Is(rest[0], "not") ? 1 : 0;
            return rest.Count > not && rest[not].Kind == Kind.Open && Match(rest, not) == rest.Count - 1 && !Query(rest, not);
        }

        private static bool Condition(string start, List<Token> rest, int col, List<string> lines)
        {
            var not = Is(rest[0], "not") ? 1 : 0;
            if (Group(rest))
            {
                var inner = rest.Skip(not + 1).Take(rest.Count - not - 2).ToList();
                if (inner.Count == 0) return false;
                lines.Add(start + (not == 1 ? rest[0].Value + " " : "") + "(");
                if (!Conditions("", inner, col + STEP, lines)) return false;
                lines.Add(new string(' ', col) + ")");
                return true;
            }
            return Run(start, rest, col, lines);
        }

        // A join: what it joins, then on and its conditions — on the same line when there is one,
        // else one per line, a level in from the gutter, the operator at the end of each.
        private static bool Join(string lead, List<Token> body, int col, int indent, List<string> lines)
        {
            var on = -1;
            for (int i = 0, depth = 0, cases = 0; i < body.Count; i++)
            {
                if (body[i].Kind == Kind.Open) depth++;
                else if (body[i].Kind == Kind.Close) depth--;
                else if (Is(body[i], "case")) cases++;
                else if (Is(body[i], "end")) cases--;
                else if (depth == 0 && cases == 0 && Is(body[i], "on")) { on = i; break; }
            }
            if (on < 0) return Run(lead, body, col, lines);
            var what = body.Take(on).ToList();
            var conditions = body.Skip(on + 1).ToList();
            if (what.Count == 0 || conditions.Count == 0) return false;
            var items = SplitConditions(conditions);
            if (items == null) return false;
            var line = items.Count == 1 && !Group(conditions) && !conditions.Where((x, i) => x.Kind == Kind.Open && Query(conditions, i)).Any() ? Inline(conditions) : null;
            if (!Run(lead, what, col, lines)) return false;
            if (line != null)
            {
                lines[lines.Count - 1] += " " + body[on].Value + " " + line;
                return true;
            }
            lines[lines.Count - 1] += " " + body[on].Value;
            return Conditions("", conditions, indent + GUTTER + STEP, lines);
        }

        // Tokens along a line from start; a subquery in brackets opens onto lines of its own (the
        // brackets at col, its statement a level in), the tokens after it going on from the ")".
        private static bool Run(string start, List<Token> t, int col, List<string> lines)
        {
            var pad = new string(' ', col);
            var line = start;
            var piece = new List<Token>();
            for (var i = 0; i < t.Count; i++)
            {
                if (t[i].Kind == Kind.Open && Query(t, i))
                {
                    var close = Match(t, i);
                    if (close < 0) return false;
                    var text = piece.Count > 0 ? Inline(piece) : "";
                    if (text == null) return false;
                    if (text.Length > 0) { lines.Add(line + text); lines.Add(pad + "("); }
                    else lines.Add(line + "(");
                    if (!Statement(t.Skip(i + 1).Take(close - i - 1).ToList(), col + STEP, lines, null)) return false;
                    line = pad + ")";
                    piece = new List<Token>();
                    i = close;
                    if (i + 1 < t.Count && t[i + 1].Kind != Kind.Comma && t[i + 1].Kind != Kind.Close && t[i + 1].Kind != Kind.Dot) line += " ";
                    continue;
                }
                piece.Add(t[i]);
            }
            var rest = piece.Count > 0 ? Inline(piece) : "";
            if (rest == null) return false;
            lines.Add((line + rest).TrimEnd());
            return true;
        }

        // True when the bracket at open holds a query (select or with first).
        private static bool Query(List<Token> t, int open)
        {
            var i = open + 1;
            while (i < t.Count && t[i].Kind == Kind.Comment) i++;
            return i < t.Count && (Is(t[i], "select") || Is(t[i], "with"));
        }

        private sealed class Piece { public List<Token> Parts = new List<Token>(); public Token Op; }

        // Tokens split where at says, at this level (outside brackets and case … end).
        private static List<Piece> Split(List<Token> t, Func<Token, bool> at)
        {
            var pieces = new List<Piece> { new Piece() };
            for (int i = 0, depth = 0, cases = 0; i < t.Count; i++)
            {
                var x = t[i];
                if (x.Kind == Kind.Open) depth++;
                else if (x.Kind == Kind.Close) depth--;
                else if (Is(x, "case")) cases++;
                else if (Is(x, "end")) cases--;
                if (depth < 0 || cases < 0) return null;
                if (depth == 0 && cases == 0 && at(x)) { pieces[pieces.Count - 1].Op = x; pieces.Add(new Piece()); continue; }
                pieces[pieces.Count - 1].Parts.Add(x);
            }
            if (pieces.Any(p => p.Parts.Count == 0)) return null;
            return pieces;
        }

        private static List<Piece> SplitConditions(List<Token> t)
        {
            var between = false;
            return Split(t, x =>
            {
                if (Is(x, "between")) { between = true; return false; }
                if (Is(x, "and") && between) { between = false; return false; }
                return Is(x, "and") || Is(x, "or");
            });
        }

        // Tokens along a line, single spaces between them but none inside brackets, before a comma
        // or around a dot; null when a comment is among them.
        private static string Inline(List<Token> t)
        {
            var sb = new StringBuilder();
            for (var i = 0; i < t.Count; i++)
            {
                var x = t[i];
                if (x.Kind == Kind.Comment) return null;
                if (i > 0 && Space(t, i)) sb.Append(' ');
                sb.Append(x.Value);
            }
            return sb.ToString();
        }

        // An operand ends with this token: a sign after it is an operator, a bracket after it a call.
        private static bool Ends(Token x) =>
            x != null && (x.Kind == Kind.Number || x.Kind == Kind.Text || x.Kind == Kind.Name || x.Kind == Kind.Close || x.Kind == Kind.Word && !keywords.Contains(x.Value) || x.Kind == Kind.Op && x.Value == "*");

        private static bool Space(List<Token> t, int i)
        {
            var a = t[i - 1]; var b = t[i];
            if (a.Kind == Kind.Open || a.Kind == Kind.Dot) return false;
            if (b.Kind == Kind.Close || b.Kind == Kind.Comma || b.Kind == Kind.Dot) return false;
            if (b.Kind == Kind.Open) return !(a.Kind == Kind.Word && !keywords.Contains(a.Value) || a.Kind == Kind.Name);
            // A sign after an operator, a bracket, a comma or a keyword: no space after it.
            if (a.Kind == Kind.Op && (a.Value == "-" || a.Value == "+" || a.Value == "~") && !Ends(i >= 2 ? t[i - 2] : null)) return false;
            return true;
        }
    }
}
