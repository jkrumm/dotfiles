import { describe, expect, test, setDefaultTimeout } from "bun:test"
setDefaultTimeout(30_000)
import { parseLayout, plan, type Layout, type Pin } from "./ardia-sidebar.ts"

const layout: Layout = {
  tiles: [{ name: "Desk", url: "https://desk.example.com" }],
  folders: [{ name: "Media", icon: "symbol:film", tabs: [{ name: "Films", url: "https://films.example.com/home" }, { name: "Books", url: "https://books.example.com" }] }],
}
const pin = (p: Partial<Pin> & { id: string; home: string }): Pin => ({ kind: "row", group: null, customTitle: null, title: "", ...p })

describe("plan", () => {
  test("an empty sidebar gets every entry, named, filed and put to sleep", () => {
    const { ops, homes, unknown } = plan(layout, [], [])
    expect(ops).toEqual([
      { op: "open", urls: ["https://desk.example.com"], pin: "tile" },
      { op: "tab.rename", tab: "$0", title: "Desk" },
      { op: "open", urls: ["https://films.example.com/home"], pin: "row" },
      { op: "tab.rename", tab: "$2", title: "Films" },
      { op: "open", urls: ["https://books.example.com"], pin: "row" },
      { op: "tab.rename", tab: "$4", title: "Books" },
      { op: "group.create", tabs: ["$2", "$4"], name: "Media", icon: "symbol:film", collapsed: true },
      { op: "tab.move", tabs: ["$4"], after: "$2" },
      { op: "tab.sleep", tabs: ["$0", "$2", "$4"] },
    ])
    expect(homes).toEqual([])
    expect(unknown).toEqual([])
  })

  const settled = [
    pin({ id: "t1", kind: "tile", customTitle: "Desk", home: "https://desk.example.com/" }),
    pin({ id: "t2", group: "g1", customTitle: "Films", home: "https://films.example.com/home" }),
    pin({ id: "t3", group: "g1", customTitle: "Books", home: "https://books.example.com" }),
  ]

  test("a settled sidebar needs nothing", () => {
    const { ops, homes, changes } = plan(layout, settled, [{ id: "g1", name: "Media" }])
    expect({ ops, homes, changes }).toEqual({ ops: [], homes: [], changes: [] })
  })

  test("an unnamed pin on the same host is taken over, re-homed and moved", () => {
    const old = pin({ id: "t2", home: "https://films.example.com/login" })
    const { ops, homes } = plan(layout, [settled[0]!, old, settled[2]!], [{ id: "g1", name: "Media" }])
    expect(homes).toEqual([{ tab: "t2", url: "https://films.example.com/home", inFolder: false }])
    expect(ops).toEqual([
      { op: "tab.rename", tab: "t2", title: "Films" },
      { op: "tab.move", tabs: ["t2"], group: "g1" },
      { op: "tab.move", tabs: ["t3"], after: "t2" },
    ])
  })

  test("a folder in another order is put in order, once", () => {
    const { ops, changes } = plan(layout, [settled[0]!, settled[2]!, settled[1]!], [{ id: "g1", name: "Media" }])
    expect(ops).toEqual([{ op: "tab.move", tabs: ["t3"], after: "t2" }])
    expect(changes).toEqual(["order Media"])
  })

  test("a page title that equals the name needs no rename", () => {
    const films = { ...settled[1]!, customTitle: null, title: "Films" }
    expect(plan(layout, [settled[0]!, films, settled[2]!], [{ id: "g1", name: "Media" }]).changes).toEqual([])
  })

  test("a pin the owner named himself is never taken over by host, and is reported", () => {
    const own = pin({ id: "t9", customTitle: "My film", home: "https://films.example.com/42" })
    const { ops, unknown } = plan(layout, [...settled, own], [{ id: "g1", name: "Media" }])
    expect(ops).toEqual([])
    expect(unknown).toEqual([own])
  })
})

describe("parseLayout", () => {
  test("refuses a name used twice and an entry without an address", () => {
    const twice = { tiles: [layout.tiles[0], layout.tiles[0]], folders: [] }
    expect(() => parseLayout(JSON.stringify(twice))).toThrow("used twice")
    expect(() => parseLayout(JSON.stringify({ tiles: [{ name: "x" }], folders: [] }))).toThrow("not a {name, url} entry")
  })
})
