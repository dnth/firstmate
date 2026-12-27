// Nothing is touched while the page says it is loading. Otherwise the clicker leaves
// before 20 seconds pass and busyStateSettles can never fail.
import * as defaults from "@antithesishq/bombadil/browser/defaults/actions";
import * as rules from "./rules.ts";
export * from "@antithesishq/bombadil/browser/defaults/properties";
export { busyStateSettles, controlsReachable, idle, noBrokenOutput, touchTargets } from "./rules.ts";
export * from "./app.ts";

export const clicks = rules.clicks.when(rules.calm);
export const pickFile = rules.pickFile.when(rules.calm);
export const typeSearch = rules.typeSearch.when(rules.calm);
export const hovers = defaults.hovers.when(rules.calm);
export const inputs = defaults.inputs.when(rules.calm);
export const scroll = defaults.scroll.when(rules.calm);
export const viewports = defaults.viewports.when(rules.calm);
