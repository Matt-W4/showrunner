// ShowrunnerClient.cs - single-file Unity client for the Showrunner NPC server.
// Zero third-party dependencies (UnityWebRequest + a tiny built-in JSON parser/serializer).
//
// USAGE
//   1. Drop this file into your project and add the ShowrunnerClient component to a GameObject.
//   2. Set baseUrl (default http://localhost:8000) and timeoutSeconds in the inspector.
//   3. Call Interact from any script:
//
//      public ShowrunnerClient showrunner;
//
//      void Talk(string text) {
//          var world = new Dictionary<string, object> {
//              { "time", "night" }, { "player_gold", 12 }, { "in_town", true }
//          };
//          showrunner.Interact("blacksmith", text, world,
//              new[] { "none", "give_item", "attack" },
//              resp => {
//                  Debug.Log($"[{resp.Emotion}] {resp.Dialogue}");
//                  // ALWAYS validate the action game-side before executing it:
//                  if (resp.ActionType == "give_item" && resp.Params.TryGetValue("item", out var item))
//                      Debug.Log("Give " + item);
//              },
//              err => Debug.LogWarning("Showrunner error: " + err));
//      }
//
//   Also: ClearMemory(npcId, onDone, onError) and Health(onSuccess, onError).
//   Errors are reported through onError and never thrown.

using System;
using System.Collections;
using System.Collections.Generic;
using System.Globalization;
using System.Text;
using UnityEngine;
using UnityEngine.Networking;

namespace Showrunner
{
    /// <summary>Typed NPC turn returned by the server.</summary>
    [Serializable]
    public class ShowrunnerResponse
    {
        public static readonly string[] ValidEmotions = { "neutral", "happy", "angry", "reluctant", "suspicious" };

        public string Dialogue = "...";
        /// <summary>One of neutral/happy/angry/reluctant/suspicious (unknown values become "neutral").</summary>
        public string Emotion = "neutral";
        public string ActionType = "none";
        /// <summary>Action-specific parameters (values are string/double/bool/null/List/Dictionary).</summary>
        public Dictionary<string, object> Params = new Dictionary<string, object>();
        public string MemorySummary = "";
        public bool FallbackUsed;

        /// <summary>Build from a parsed JSON object; tolerant of missing/invalid fields.</summary>
        public static ShowrunnerResponse FromJson(Dictionary<string, object> root)
        {
            var r = new ShowrunnerResponse();
            if (root == null) return r;
            if (root.TryGetValue("dialogue", out var d) && d is string ds) r.Dialogue = ds;
            if (root.TryGetValue("emotion", out var e) && e is string es && Array.IndexOf(ValidEmotions, es) >= 0)
                r.Emotion = es;
            if (root.TryGetValue("action", out var a) && a is Dictionary<string, object> act)
            {
                if (act.TryGetValue("type", out var t) && t is string ts && ts.Length > 0) r.ActionType = ts;
                if (act.TryGetValue("params", out var p) && p is Dictionary<string, object> pd) r.Params = pd;
            }
            if (root.TryGetValue("memory_summary", out var m) && m is string ms) r.MemorySummary = ms;
            if (root.TryGetValue("fallback_used", out var f) && f is bool fb) r.FallbackUsed = fb;
            return r;
        }
    }

    /// <summary>MonoBehaviour client for the Showrunner HTTP API.</summary>
    public class ShowrunnerClient : MonoBehaviour
    {
        [Tooltip("Showrunner server URL, no trailing slash needed.")]
        public string baseUrl = "http://localhost:8000";
        [Tooltip("Request timeout in seconds (local LLMs can be slow).")]
        public int timeoutSeconds = 60;
        [Tooltip("Optional Ollama model override sent with every Interact call.")]
        public string modelOverride = "";

        /// <summary>POST /v1/npc/interact. Runs as a coroutine; callbacks fire on the main thread.</summary>
        public Coroutine Interact(string npcId, string playerInput,
            Dictionary<string, object> worldState, IList<string> allowedActions,
            Action<ShowrunnerResponse> onSuccess, Action<string> onError)
        {
            return StartCoroutine(InteractRoutine(npcId, playerInput, worldState, allowedActions, onSuccess, onError));
        }

        /// <summary>Coroutine form, usable with <c>yield return client.InteractRoutine(...)</c>.</summary>
        public IEnumerator InteractRoutine(string npcId, string playerInput,
            Dictionary<string, object> worldState, IList<string> allowedActions,
            Action<ShowrunnerResponse> onSuccess, Action<string> onError)
        {
            var body = new Dictionary<string, object>
            {
                { "npc_id", npcId ?? "" },
                { "player_input", playerInput ?? "" },
                { "world_state", worldState ?? new Dictionary<string, object>() },
                { "allowed_actions", allowedActions != null ? new List<string>(allowedActions) : new List<string> { "none" } },
            };
            if (!string.IsNullOrEmpty(modelOverride)) body["model"] = modelOverride;

            string json;
            try { json = MiniJson.Serialize(body); }
            catch (Exception ex) { Fail(onError, "Could not serialize request: " + ex.Message); yield break; }

            using (var req = new UnityWebRequest(Url("/v1/npc/interact"), "POST"))
            {
                req.uploadHandler = new UploadHandlerRaw(Encoding.UTF8.GetBytes(json));
                req.downloadHandler = new DownloadHandlerBuffer();
                req.SetRequestHeader("Content-Type", "application/json");
                req.timeout = timeoutSeconds;
                yield return req.SendWebRequest();

                if (req.result != UnityWebRequest.Result.Success)
                {
                    Fail(onError, Describe(req));
                    yield break;
                }
                var root = MiniJson.Deserialize(req.downloadHandler.text) as Dictionary<string, object>;
                if (root == null) { Fail(onError, "Invalid JSON response from server."); yield break; }
                Succeed(onSuccess, ShowrunnerResponse.FromJson(root));
            }
        }

        /// <summary>DELETE /v1/npc/{npcId}/memory.</summary>
        public Coroutine ClearMemory(string npcId, Action onDone, Action<string> onError)
        {
            return StartCoroutine(ClearMemoryRoutine(npcId, onDone, onError));
        }

        private IEnumerator ClearMemoryRoutine(string npcId, Action onDone, Action<string> onError)
        {
            using (var req = UnityWebRequest.Delete(Url("/v1/npc/" + UnityWebRequest.EscapeURL(npcId ?? "") + "/memory")))
            {
                req.downloadHandler = new DownloadHandlerBuffer();
                req.timeout = timeoutSeconds;
                yield return req.SendWebRequest();
                if (req.result != UnityWebRequest.Result.Success) { Fail(onError, Describe(req)); yield break; }
                try { onDone?.Invoke(); } catch (Exception ex) { Debug.LogException(ex); }
            }
        }

        /// <summary>GET /health. Returns the parsed JSON object (status, ollama_connected, models, ...).</summary>
        public Coroutine Health(Action<Dictionary<string, object>> onSuccess, Action<string> onError)
        {
            return StartCoroutine(HealthRoutine(onSuccess, onError));
        }

        private IEnumerator HealthRoutine(Action<Dictionary<string, object>> onSuccess, Action<string> onError)
        {
            using (var req = UnityWebRequest.Get(Url("/health")))
            {
                req.timeout = timeoutSeconds;
                yield return req.SendWebRequest();
                if (req.result != UnityWebRequest.Result.Success) { Fail(onError, Describe(req)); yield break; }
                var root = MiniJson.Deserialize(req.downloadHandler.text) as Dictionary<string, object>;
                if (root == null) { Fail(onError, "Invalid JSON response from /health."); yield break; }
                try { onSuccess?.Invoke(root); } catch (Exception ex) { Debug.LogException(ex); }
            }
        }

        // ---- helpers -------------------------------------------------------------------------

        private string Url(string path) { return (baseUrl ?? "").TrimEnd('/') + path; }

        private static string Describe(UnityWebRequest req)
        {
            string detail = req.downloadHandler != null ? req.downloadHandler.text : "";
            return $"{req.result}: {req.error} (HTTP {req.responseCode}) {detail}".Trim();
        }

        private static void Fail(Action<string> onError, string message)
        {
            try { onError?.Invoke(message); } catch (Exception ex) { Debug.LogException(ex); }
        }

        private static void Succeed(Action<ShowrunnerResponse> onSuccess, ShowrunnerResponse resp)
        {
            try { onSuccess?.Invoke(resp); } catch (Exception ex) { Debug.LogException(ex); }
        }
    }

    /// <summary>
    /// Minimal JSON parser/serializer. Maps: object -> Dictionary&lt;string, object&gt;,
    /// array -> List&lt;object&gt;, string, double, bool, null.
    /// Serialize accepts those plus other numeric types, IDictionary, IEnumerable, Vector2/3 and enums.
    /// </summary>
    public static class MiniJson
    {
        public static object Deserialize(string json)
        {
            if (string.IsNullOrEmpty(json)) return null;
            try
            {
                var p = new Parser(json);
                return p.ParseValue();
            }
            catch (Exception) { return null; }
        }

        public static string Serialize(object obj)
        {
            var sb = new StringBuilder();
            WriteValue(sb, obj);
            return sb.ToString();
        }

        private sealed class Parser
        {
            private readonly string s;
            private int i;
            public Parser(string text) { s = text; }

            private void Ws() { while (i < s.Length && char.IsWhiteSpace(s[i])) i++; }

            public object ParseValue()
            {
                Ws();
                if (i >= s.Length) throw new FormatException("Unexpected end");
                char c = s[i];
                switch (c)
                {
                    case '{': return ParseObject();
                    case '[': return ParseArray();
                    case '"': return ParseString();
                    case 't': Expect("true"); return true;
                    case 'f': Expect("false"); return false;
                    case 'n': Expect("null"); return null;
                    default: return ParseNumber();
                }
            }

            private void Expect(string word)
            {
                if (string.CompareOrdinal(s, i, word, 0, word.Length) != 0) throw new FormatException("Bad literal");
                i += word.Length;
            }

            private Dictionary<string, object> ParseObject()
            {
                var d = new Dictionary<string, object>();
                i++; // {
                Ws();
                if (i < s.Length && s[i] == '}') { i++; return d; }
                while (true)
                {
                    Ws();
                    string key = ParseString();
                    Ws();
                    if (i >= s.Length || s[i] != ':') throw new FormatException("Expected ':'");
                    i++;
                    d[key] = ParseValue();
                    Ws();
                    if (i >= s.Length) throw new FormatException("Unterminated object");
                    if (s[i] == ',') { i++; continue; }
                    if (s[i] == '}') { i++; return d; }
                    throw new FormatException("Expected ',' or '}'");
                }
            }

            private List<object> ParseArray()
            {
                var l = new List<object>();
                i++; // [
                Ws();
                if (i < s.Length && s[i] == ']') { i++; return l; }
                while (true)
                {
                    l.Add(ParseValue());
                    Ws();
                    if (i >= s.Length) throw new FormatException("Unterminated array");
                    if (s[i] == ',') { i++; continue; }
                    if (s[i] == ']') { i++; return l; }
                    throw new FormatException("Expected ',' or ']'");
                }
            }

            private string ParseString()
            {
                if (i >= s.Length || s[i] != '"') throw new FormatException("Expected string");
                i++;
                var sb = new StringBuilder();
                while (i < s.Length)
                {
                    char c = s[i++];
                    if (c == '"') return sb.ToString();
                    if (c != '\\') { sb.Append(c); continue; }
                    if (i >= s.Length) break;
                    char e = s[i++];
                    switch (e)
                    {
                        case '"': sb.Append('"'); break;
                        case '\\': sb.Append('\\'); break;
                        case '/': sb.Append('/'); break;
                        case 'b': sb.Append('\b'); break;
                        case 'f': sb.Append('\f'); break;
                        case 'n': sb.Append('\n'); break;
                        case 'r': sb.Append('\r'); break;
                        case 't': sb.Append('\t'); break;
                        case 'u':
                            if (i + 4 > s.Length) throw new FormatException("Bad \\u escape");
                            sb.Append((char)Convert.ToInt32(s.Substring(i, 4), 16));
                            i += 4;
                            break;
                        default: throw new FormatException("Bad escape");
                    }
                }
                throw new FormatException("Unterminated string");
            }

            private object ParseNumber()
            {
                int start = i;
                while (i < s.Length && "+-0123456789.eE".IndexOf(s[i]) >= 0) i++;
                if (start == i) throw new FormatException("Unexpected character");
                return double.Parse(s.Substring(start, i - start), NumberStyles.Float, CultureInfo.InvariantCulture);
            }
        }

        private static void WriteValue(StringBuilder sb, object v)
        {
            switch (v)
            {
                case null: sb.Append("null"); break;
                case string str: WriteString(sb, str); break;
                case bool b: sb.Append(b ? "true" : "false"); break;
                case char ch: WriteString(sb, ch.ToString()); break;
                case float f: sb.Append(Num(f)); break;
                case double d: sb.Append(Num(d)); break;
                case decimal m: sb.Append(m.ToString(CultureInfo.InvariantCulture)); break;
                case sbyte _: case byte _: case short _: case ushort _:
                case int _: case uint _: case long _: case ulong _:
                    sb.Append(Convert.ToString(v, CultureInfo.InvariantCulture)); break;
                case Enum en: WriteString(sb, en.ToString()); break;
                case Vector2 v2: WriteValue(sb, new List<object> { v2.x, v2.y }); break;
                case Vector3 v3: WriteValue(sb, new List<object> { v3.x, v3.y, v3.z }); break;
                case System.Collections.IDictionary dict:
                    sb.Append('{');
                    bool first = true;
                    foreach (System.Collections.DictionaryEntry kv in dict)
                    {
                        if (!first) sb.Append(',');
                        first = false;
                        WriteString(sb, Convert.ToString(kv.Key, CultureInfo.InvariantCulture));
                        sb.Append(':');
                        WriteValue(sb, kv.Value);
                    }
                    sb.Append('}');
                    break;
                case System.Collections.IEnumerable list:
                    sb.Append('[');
                    bool firstItem = true;
                    foreach (var item in list)
                    {
                        if (!firstItem) sb.Append(',');
                        firstItem = false;
                        WriteValue(sb, item);
                    }
                    sb.Append(']');
                    break;
                default: WriteString(sb, v.ToString()); break;
            }
        }

        private static string Num(double d)
        {
            if (double.IsNaN(d) || double.IsInfinity(d)) return "null";
            return d.ToString("R", CultureInfo.InvariantCulture);
        }

        private static void WriteString(StringBuilder sb, string s)
        {
            sb.Append('"');
            foreach (char c in s)
            {
                switch (c)
                {
                    case '"': sb.Append("\\\""); break;
                    case '\\': sb.Append("\\\\"); break;
                    case '\b': sb.Append("\\b"); break;
                    case '\f': sb.Append("\\f"); break;
                    case '\n': sb.Append("\\n"); break;
                    case '\r': sb.Append("\\r"); break;
                    case '\t': sb.Append("\\t"); break;
                    default:
                        if (c < ' ') sb.Append("\\u").Append(((int)c).ToString("x4"));
                        else sb.Append(c);
                        break;
                }
            }
            sb.Append('"');
        }
    }
}
