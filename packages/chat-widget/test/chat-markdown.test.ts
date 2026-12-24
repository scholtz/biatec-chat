import { describe, it, expect } from "vitest";
import { mount } from "@vue/test-utils";
import MarkdownText from "../src/components/chat/MarkdownText";
import { parseBlocks, parseInline, type Inline } from "../src/components/chat/format";

const plain = (nodes: Inline[]): string =>
  nodes.map((n) => ("text" in n ? n.text : plain(n.children))).join("");

const render = (text: string) => mount(MarkdownText, { props: { text } });

describe("inline Markdown", () => {
  it("parses strong, em, code and links", () => {
    expect(parseInline("a **b** *c* `d` [e](https://biatec.io)")).toEqual([
      { kind: "text", text: "a " },
      { kind: "strong", children: [{ kind: "text", text: "b" }] },
      { kind: "text", text: " " },
      { kind: "em", children: [{ kind: "text", text: "c" }] },
      { kind: "text", text: " " },
      { kind: "code", text: "d" },
      { kind: "text", text: " " },
      { kind: "link", href: "https://biatec.io/", children: [{ kind: "text", text: "e" }] },
      { kind: "text", text: " " },
      { kind: "host", text: "(biatec.io)" },
    ]);
  });

  it("keeps unclosed markers as literal text, as mid-stream", () => {
    expect(parseInline("1. **How much EUR")).toEqual([{ kind: "text", text: "1. **How much EUR" }]);
    expect(parseInline("price `1.2")).toEqual([{ kind: "text", text: "price `1.2" }]);
    expect(parseInline("a * b * c")).toEqual([{ kind: "text", text: "a * b * c" }]);
  });

  it("leaves snake_case and asset ids alone", () => {
    expect(plain(parseInline("pool_app_id and snake_case_name"))).toBe("pool_app_id and snake_case_name");
    expect(parseInline("pool_app_id")).toEqual([{ kind: "text", text: "pool_app_id" }]);
    expect(plain(parseInline("MAX__FEE__BPS and pool__id"))).toBe("MAX__FEE__BPS and pool__id");
    expect(parseInline("2*3*4 and 1e6*price*qty")).toEqual([{ kind: "text", text: "2*3*4 and 1e6*price*qty" }]);
  });

  it("parses ***bold italic*** without stray markers, and __bold__ and _em_ at word edges", () => {
    expect(parseInline("***important***")).toEqual([{ kind: "strong", children: [{ kind: "em", children: [{ kind: "text", text: "important" }] }] }]);
    expect(parseInline("__b__ _e_")).toEqual([
      { kind: "strong", children: [{ kind: "text", text: "b" }] },
      { kind: "text", text: " " },
      { kind: "em", children: [{ kind: "text", text: "e" }] },
    ]);
  });

  it("always shows the link's real host when the label doesn't contain it", () => {
    expect(plain(parseInline("[https://web.biatec.io/signin](https://phish.example/signin)"))).toBe(
      "https://web.biatec.io/signin (phish.example)",
    );
    expect(plain(parseInline("[https://biatec.io](https://biatec.io)"))).toBe("https://biatec.io");
  });

  it.each([
    ["https://chat.biatec.io", "https://tec.io/x", "tec.io"], // the host is a part of the label's own host (BCHAT-074)
    ["https://chat.biatec.io@tec.io/x", "https://tec.io/x", "tec.io"],
    ["https://chat.biatec.io/tec.io", "https://tec.io/x", "tec.io"],
    ["tec.io.biatec.io", "https://tec.io/", "tec.io"],
    ["Sign in at chat.biatec.io (not tec.io)", "https://tec.io/", "tec.io"],
    ["biatec.io", "https://biatec.io:8443/", "biatec.io:8443"],
  ])("a label that only contains the host does not hide it: [%s](%s)", (label, href, host) => {
    expect(plain(parseInline(`[${label}](${href})`))).toBe(`${label} (${host})`);
  });

  it.each(["tec.io", "TEC.io", "https://tec.io", "https://tec.io/", "**tec.io**"])("the label %s is the host itself: it is not repeated", (label) => {
    expect(plain(parseInline(`[${label}](https://tec.io/x)`))).not.toContain("(");
  });

  // An unclosed override also reverses what follows it in the paragraph: "(tahc.ws)" would read as another host.
  it.each([
    ["an override at the end of the label", "[Sign in\u202E](https://oi.cetaib.tahc.ws/x)"],
    ["an override before the link", "See \u202Ehere: [Sign in](https://oi.cetaib.tahc.ws/x)"],
    ["an isolate opener in the label", "[\u2067Sign in](https://oi.cetaib.tahc.ws/x)"],
    ["an override in emphasis", "**\u202Enow** [Sign in](https://oi.cetaib.tahc.ws/x)"],
  ])("%s does not reach the text", (_name, text) => {
    const w = mount(MarkdownText, { props: { text } });
    expect(w.text()).not.toMatch(/[\u061C\u200E\u200F\u202A-\u202E\u2066-\u2069]/);
    expect(w.text()).toContain("Sign in (oi.cetaib.tahc.ws)");
  });

  it("the host stands in its own left-to-right isolate, outside the link", () => {
    const w = mount(MarkdownText, { props: { text: "[\u05D0\u05D1](https://tec.io/x) \u05D2" } });
    expect(w.get("bdi[dir=ltr]").text()).toBe("(tec.io)");
    expect(w.find("a bdi").exists()).toBe(false);
    expect(w.text()).toBe("\u05D0\u05D1 (tec.io) \u05D2");
  });

  it("a direction control written as an HTML entity stays visible text", () => {
    expect(plain(parseInline("[x&#x202E;](https://tec.io/x)"))).toBe("x&#x202E; (tec.io)");
  });

  it("drops non-http(s) link targets and keeps the label as text", () => {
    expect(parseInline("[x](javascript:alert(1))")).toEqual([{ kind: "text", text: "x" }]);
    expect(parseInline("[x](data:text/html,hi)")).toEqual([{ kind: "text", text: "x" }]);
    expect(parseInline("[**Open**](javascript:x)")).toEqual([{ kind: "strong", children: [{ kind: "text", text: "Open" }] }]);
  });
});

describe("block Markdown", () => {
  it("parses headings, ordered lists with a start, nested lists, code, quotes and rules", () => {
    const blocks = parseBlocks("# Title\n\n3. three\n4. four\n   - sub\n\n```js\nlet a = 1;\n```\n> quoted\n\n---");
    expect(blocks.map((b) => b.kind)).toEqual(["heading", "ol", "code", "quote", "hr"]);
    const ol = blocks[1]!;
    expect(ol.kind === "ol" && ol.start).toBe(3);
    expect(ol.kind === "ol" && ol.items[1]!.sublists?.[0]?.kind).toBe("ul");
    expect(blocks[2]).toEqual({ kind: "code", text: "let a = 1;" });
  });

  it("keeps a trailing # that isn't a closing sequence", () => {
    expect(parseBlocks("# Learn C#")).toEqual([{ kind: "heading", level: 1, content: [{ kind: "text", text: "Learn C#" }] }]);
    expect(parseBlocks("## Pools ##")).toEqual([{ kind: "heading", level: 2, content: [{ kind: "text", text: "Pools" }] }]);
  });

  it("keeps every nested item when nested lists of both kinds follow each other", () => {
    const [ol] = parseBlocks("1. a\n   - x\n   - y\n   1. z");
    const subs = ol!.kind === "ol" ? ol!.items[0]!.sublists! : [];
    expect(subs.map((l) => [l.kind, l.items.map((it) => plain(it.content))])).toEqual([["ul", ["x", "y"]], ["ol", ["z"]]]);
  });

  it("keeps a loose list together, with indented detail inside its item", () => {
    const blocks = parseBlocks("1. **Step**\n\n   detail\n\n2. next\n\nAfter");
    expect(blocks.map((b) => b.kind)).toEqual(["ol", "p"]);
    const ol = blocks[0]!;
    expect(ol.kind === "ol" && ol.items.map((it) => plain(it.content))).toEqual(["Step\ndetail", "next"]);
  });

  it("attaches continuation lines by indentation and joins inline spans across them", () => {
    const [ul] = parseBlocks("- a\n  - b\n  continued");
    expect(ul!.kind === "ul" && plain(ul!.items[0]!.content)).toBe("a\ncontinued");
    const [ol] = parseBlocks("1. **long\n   bold**");
    expect(ol!.kind === "ol" && ol!.items[0]!.content).toEqual([{ kind: "strong", children: [{ kind: "text", text: "long\nbold" }] }]);
  });

  it("runs an unclosed code fence to the end of the text", () => {
    expect(parseBlocks("Here:\n```\nline 1\nline 2")).toEqual([
      { kind: "p", content: [{ kind: "text", text: "Here:" }] },
      { kind: "code", text: "line 1\nline 2" },
    ]);
  });
});

describe("MarkdownText rendering", () => {
  it("renders the demo reply with bold numbered items and no raw asterisks", () => {
    const w = render(
      "To add liquidity, I need:\n\n1. **How much EURS** do you want to deposit?\n2. **How much USDC** do you want to deposit?\n\n(EURS has 6 decimals.)",
    );
    const items = w.findAll("ol.bc-numbered > li");
    expect(items.map((li) => li.text())).toEqual(["How much EURS do you want to deposit?", "How much USDC do you want to deposit?"]);
    expect(items[0]!.get("strong").text()).toBe("How much EURS");
    expect(w.text()).not.toContain("**");
  });

  it("renders headings, italics, inline and block code", () => {
    const w = render("## Pools\n\n*fee* `0.1%`\n\n```\n{\"a\":1}\n```");
    expect(w.get("h3.bc-heading").text()).toBe("Pools");
    expect(w.get("em").text()).toBe("fee");
    expect(w.get("code.bc-inline-code").text()).toBe("0.1%");
    expect(w.get("pre.bc-code-block code").text()).toBe('{"a":1}');
  });

  it("shows HTML in model text as literal text, never as elements", () => {
    const w = render('<script>alert(1)</script> <img src=x onerror="alert(1)"> **<b>bold</b>**\n\n- <i>item</i>');
    expect(w.find("script").exists()).toBe(false);
    expect(w.find("img").exists()).toBe(false);
    expect(w.find("b").exists()).toBe(false);
    expect(w.find("i").exists()).toBe(false);
    expect(w.get(".bc-para").text()).toContain("<script>alert(1)</script>");
    expect(w.get("strong").text()).toBe("<b>bold</b>");
    expect(w.get(".bc-bullets li").text()).toBe("<i>item</i>");
  });

  it("links only http(s) targets, opening in a new tab without an opener", () => {
    const w = render("[safe](https://biatec.io) and [bad](javascript:alert(1))");
    const links = w.findAll("a");
    expect(links).toHaveLength(1);
    expect(links[0]!.attributes()).toMatchObject({ href: "https://biatec.io/", title: "https://biatec.io/", target: "_blank", rel: "noopener noreferrer" });
    expect(w.text()).toBe("safe (biatec.io) and bad");
  });

  it("re-renders cleanly as a reply streams in", async () => {
    const w = render("1. **How");
    expect(w.get("ol li").text()).toBe("**How");
    await w.setProps({ text: "1. **How much** EURS?" });
    expect(w.get("ol li strong").text()).toBe("How much");
  });
});
