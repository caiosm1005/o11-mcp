using System.Collections.Generic;
using System.Linq;
using System.Text;

// Formats the text of an OutSystems expression, as layoutFlows does for every expression in a
// flow: only the whitespace between tokens changes, never a text or date literal. How it lays an
// expression out: bridge/LAYOUT.md § Expressions.
#nullable disable
namespace ServiceStudioBridge.Layout
{
    public static class ExpressionFormat
    {
        private const string INDENT = "    ";
        private const char BREAK = '\u0001';                  // a line break while laying out (a text literal may hold a real one)

        private enum Kind { Word, Number, Text, Date, Op, Open, Close, Comma, Dot, Colon, Comment }

        private sealed class Token
        {
            public Kind Kind;
            public string Value;
            public bool LineBefore;       // a line break in the source between this token and the one before
        }

        private enum Bracket { Group, Call, Index, List, Record }

        // A token, or a bracket with its items (split at its commas; a group has one).
        private sealed class Part
        {
            public Token Token;
            public Bracket Shape;
            public Token Open, Close;
            public List<List<Part>> Items;
            public bool IsBracket => Token == null;
        }

        /// <summary>
        /// The expression laid out, its lines joined by newline; text itself when it can't be taken
        /// apart safely (an unknown character, an unterminated literal, a type conversion with
        /// mapTo, a comment anywhere but before an operand or at the end of a line), so a text is
        /// never changed beyond its whitespace.
        /// </summary>
        public static string Format(string text, string newline)
        {
            if (string.IsNullOrWhiteSpace(text)) return text;
            var tokens = Tokenize(text);
            if (tokens == null || tokens.Count == 0) return text;
            if (tokens.Any(t => Is(t, "mapTo"))) return text;
            var at = 0;
            var parts = Parse(tokens, ref at, null);
            if (parts == null || at != tokens.Count) return text;
            var lines = new List<string>();
            if (!Block(parts, 0, lines)) return text;
            var result = string.Join(newline, lines);
            // Only the whitespace between tokens may change.
            var again = Tokenize(result);
            if (again == null || again.Count != tokens.Count) return text;
            for (var i = 0; i < tokens.Count; i++) if (again[i].Kind != tokens[i].Kind || again[i].Value != tokens[i].Value) return text;
            return result;
        }

        // ---- Tokens ---------------------------------------------------------------------

        private static List<Token> Tokenize(string s)
        {
            var tokens = new List<Token>();
            var line = false;
            for (var i = 0; i < s.Length;)
            {
                var c = s[i];
                if (c == '\n') { line = true; i++; continue; }
                if (char.IsWhiteSpace(c)) { i++; continue; }
                var start = i;
                Kind kind;
                if (c == '"')
                {
                    // A text literal, kept exactly as written: "" is a quote inside it.
                    i++;
                    while (true)
                    {
                        if (i >= s.Length) return null;
                        if (s[i] == '"') { if (i + 1 < s.Length && s[i + 1] == '"') { i += 2; continue; } i++; break; }
                        i++;
                    }
                    kind = Kind.Text;
                }
                else if (c == '#')
                {
                    i++;
                    while (i < s.Length && s[i] != '#' && s[i] != '\n') i++;
                    if (i >= s.Length || s[i] != '#') return null;
                    i++;
                    kind = Kind.Date;
                }
                else if (c == '/' && i + 1 < s.Length && s[i + 1] == '/')
                {
                    while (i < s.Length && s[i] != '\n' && s[i] != '\r') i++;
                    kind = Kind.Comment;
                }
                else if (c == '/' && i + 1 < s.Length && s[i + 1] == '*')
                {
                    var end = s.IndexOf("*/", i + 2, System.StringComparison.Ordinal);
                    if (end < 0) return null;
                    i = end + 2;
                    kind = Kind.Comment;
                }
                else if (char.IsDigit(c))
                {
                    while (i < s.Length && char.IsDigit(s[i])) i++;
                    if (i + 1 < s.Length && s[i] == '.' && char.IsDigit(s[i + 1])) { i++; while (i < s.Length && char.IsDigit(s[i])) i++; }
                    if (i < s.Length && (char.IsLetter(s[i]) || s[i] == '_')) return null;
                    kind = Kind.Number;
                }
                else if (char.IsLetter(c) || c == '_')
                {
                    while (i < s.Length && (char.IsLetterOrDigit(s[i]) || s[i] == '_')) i++;
                    kind = Kind.Word;
                }
                else if ((c == '<' || c == '>') && i + 1 < s.Length && (s[i + 1] == '=' || c == '<' && s[i + 1] == '>')) { i += 2; kind = Kind.Op; }
                else if ("+-*/=<>".IndexOf(c) >= 0) { i++; kind = Kind.Op; }
                else if (c == '(' || c == '[' || c == '{') { i++; kind = Kind.Open; }
                else if (c == ')' || c == ']' || c == '}') { i++; kind = Kind.Close; }
                else if (c == ',') { i++; kind = Kind.Comma; }
                else if (c == '.') { i++; kind = Kind.Dot; }
                else if (c == ':') { i++; kind = Kind.Colon; }
                else return null;
                var value = s.Substring(start, i - start);
                if (kind == Kind.Comment) value = value.TrimEnd();
                tokens.Add(new Token { Kind = kind, Value = value, LineBefore = line });
                line = false;
            }
            return tokens;
        }

        private static bool Is(Token t, string word) => t != null && t.Kind == Kind.Word && string.Equals(t.Value, word, System.StringComparison.OrdinalIgnoreCase);
        private static bool Logical(Part p) => !p.IsBracket && (Is(p.Token, "and") || Is(p.Token, "or"));
        private static bool Note(Part p) => !p.IsBracket && p.Token.Kind == Kind.Comment;

        // An operand ends with this part: a minus after it subtracts, a bracket after it calls or indexes.
        private static bool Ends(Part p)
        {
            if (p == null) return false;
            if (p.IsBracket) return true;
            var t = p.Token;
            return t.Kind == Kind.Number || t.Kind == Kind.Text || t.Kind == Kind.Date
                || t.Kind == Kind.Word && !(Is(t, "and") || Is(t, "or") || Is(t, "not") || Is(t, "like"));
        }

        // ---- Structure ------------------------------------------------------------------

        private static string Closing(string open) => open == "(" ? ")" : open == "[" ? "]" : "}";

        // Parts up to the closing bracket close (or the end when null), stopping before it or
        // before a comma inside a bracket. Null on a form this doesn't know.
        private static List<Part> Parse(List<Token> tokens, ref int at, string close)
        {
            var parts = new List<Part>();
            while (at < tokens.Count)
            {
                var t = tokens[at];
                if (t.Kind == Kind.Close) return close == t.Value ? parts : null;
                if (t.Kind == Kind.Comma) return close == null ? null : parts;
                if (t.Kind != Kind.Open) { parts.Add(new Part { Token = t }); at++; continue; }
                var prev = parts.LastOrDefault(p => !Note(p));
                var follows = Ends(prev);
                var shape = t.Value == "{" ? Bracket.Record
                    : t.Value == "(" ? (follows && !prev.IsBracket && prev.Token.Kind == Kind.Word ? Bracket.Call : Bracket.Group)
                    : follows ? Bracket.Index : Bracket.List;
                if (shape == Bracket.Group && follows) return null;
                at++;
                var items = new List<List<Part>>();
                while (true)
                {
                    var item = Parse(tokens, ref at, Closing(t.Value));
                    if (item == null || at >= tokens.Count) return null;
                    items.Add(item);
                    var stop = tokens[at++];
                    if (stop.Kind == Kind.Close) break;
                    if (shape == Bracket.Group) return null;
                }
                if (shape == Bracket.Group && items[0].Count == 0) return null;
                if (items.Count > 1 && items.Any(x => x.Count == 0)) return null;
                parts.Add(new Part { Shape = shape, Open = t, Close = tokens[at - 1], Items = items });
            }
            return close == null ? parts : null;
        }

        // An and/or, or a comment, anywhere in the parts.
        private static bool Breaks(List<Part> parts) => parts.Any(p => p.IsBracket ? p.Items.Any(Breaks) : Logical(p) || Note(p));

        // ---- Layout ---------------------------------------------------------------------

        // Operands joined by and/or, one per line at depth, each line but the last ending in its
        // operator. A comment goes on its own line before an operand, or at the end of the line
        // it ended in the source. False when a comment sits inside an operand.
        private static bool Block(List<Part> parts, int depth, List<string> lines)
        {
            var pad = string.Concat(Enumerable.Repeat(INDENT, depth));
            var first = lines.Count;
            var operand = new List<Part>();
            void Flush(string op)
            {
                var rows = Operand(operand, depth, true).Split(BREAK);
                lines.Add(pad + rows[0]);
                lines.AddRange(rows.Skip(1));
                if (op != null) lines[lines.Count - 1] += " " + op;
                operand.Clear();
            }
            for (var i = 0; i < parts.Count; i++)
            {
                var p = parts[i];
                if (Note(p))
                {
                    if (operand.Count > 0)
                    {
                        if (!parts.Skip(i).All(Note) || operand.Any(Note) || Operand(operand, depth, true) == null) return false;
                        Flush(null);
                    }
                    if (!p.Token.LineBefore && lines.Count > first) lines[lines.Count - 1] += " " + p.Token.Value;
                    else lines.Add(pad + p.Token.Value);
                    continue;
                }
                if (!Logical(p)) { operand.Add(p); continue; }
                if (operand.Count == 0 || Operand(operand, depth, true) == null) return false;
                Flush(p.Token.Value);
            }
            if (operand.Count > 0)
            {
                if (Operand(operand, depth, true) == null) return false;
                Flush(null);
            }
            return lines.Count > first;
        }

        // One operand. In a block, a group on its own (or after not) opens onto its own lines;
        // otherwise it runs along the line, a bracket in it opening onto lines only when an and/or
        // or a comment is inside it. Lines after the first carry their own indent, joined by BREAK.
        // Null when a comment sits inside it, or it can't stay on one line where it must.
        private static string Operand(List<Part> parts, int depth, bool block)
        {
            if (parts.Any(Note)) return null;
            var lone = parts.Count == 1 ? parts[0] : parts.Count == 2 && !parts[0].IsBracket && Is(parts[0].Token, "not") ? parts[1] : null;
            if (block && lone != null && lone.IsBracket && lone.Shape == Bracket.Group)
            {
                var open = Open(lone, depth);
                return open == null ? null : (parts.Count == 2 ? parts[0].Token.Value + " " : "") + open;
            }
            var sb = new StringBuilder();
            for (var i = 0; i < parts.Count; i++)
            {
                var p = parts[i];
                if (i > 0 && Space(i > 1 ? parts[i - 2] : null, parts[i - 1], p)) sb.Append(' ');
                if (p.IsBracket)
                {
                    var inner = p.Items.Any(Breaks) ? (block ? Open(p, depth) : null) : Inline(p);
                    if (inner == null) return null;
                    sb.Append(inner);
                }
                else sb.Append(p.Token.Value);
            }
            return sb.ToString();
        }

        // A bracket opened onto lines: its items one per line, a level in, each laid out as a
        // block, commas at their ends; the closing bracket back at this level.
        private static string Open(Part b, int depth)
        {
            var lines = new List<string>();
            for (var i = 0; i < b.Items.Count; i++)
            {
                if (b.Items[i].Count == 0) continue;
                var at = lines.Count;
                if (!Block(b.Items[i], depth + 1, lines)) return null;
                if (i + 1 < b.Items.Count)
                {
                    // The comma goes after the item's last code line, before a comment ending it.
                    var last = lines.Count - 1;
                    while (last > at && lines[last].TrimStart().StartsWith("//")) last--;
                    var row = lines[last];
                    var cut = Comment(row);
                    lines[last] = cut < 0 ? row + "," : row.Substring(0, cut).TrimEnd() + ", " + row.Substring(cut);
                }
            }
            if (lines.Count == 0) return b.Open.Value + b.Close.Value;
            return b.Open.Value + BREAK + string.Join(BREAK.ToString(), lines) + BREAK + string.Concat(Enumerable.Repeat(INDENT, depth)) + b.Close.Value;
        }

        // Where a line's trailing comment starts, outside text literals; -1 when it has none.
        private static int Comment(string row)
        {
            var quoted = false;
            for (var i = 0; i + 1 < row.Length; i++)
            {
                if (row[i] == '"') quoted = !quoted;
                else if (!quoted && row[i] == '/' && (row[i + 1] == '/' || row[i + 1] == '*')) return row.Substring(0, i).Trim().Length == 0 ? -1 : i;
            }
            return -1;
        }

        // A bracket along the line: "F(a, b)", "(a + b)", "[1, 2]", "{ A: 1 }".
        private static string Inline(Part b)
        {
            var items = new List<string>();
            foreach (var item in b.Items)
            {
                var text = Operand(item, 0, false);
                if (text == null) return null;
                items.Add(text);
            }
            var body = string.Join(", ", items);
            if (b.Shape == Bracket.Record && body.Length > 0) return "{ " + body + " }";
            return b.Open.Value + body + b.Close.Value;
        }

        // Whether a space goes between a and b along a line (before is the part before a).
        private static bool Space(Part before, Part a, Part b)
        {
            if (!a.IsBracket && a.Token.Kind == Kind.Op && a.Token.Value == "-" && !Ends(before)) return false;   // a sign
            if (!a.IsBracket && a.Token.Kind == Kind.Dot) return false;
            if (b.IsBracket) return !(b.Shape == Bracket.Call || b.Shape == Bracket.Index);
            var t = b.Token;
            return !(t.Kind == Kind.Dot || t.Kind == Kind.Comma || t.Kind == Kind.Colon);
        }
    }
}
