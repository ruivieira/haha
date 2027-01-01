//! Skills support: `SKILL.md` discovery, frontmatter parsing, replaceable
//! policy engine, presets, renderers, lexical retrieval and loader.

pub const model = @import("skills/model.zig");
pub const engine = @import("skills/engine.zig");
pub const render = @import("skills/render.zig");
pub const lexical = @import("skills/lexical.zig");
pub const frontmatter = @import("skills/frontmatter.zig");
pub const discovery = @import("skills/discovery.zig");
pub const loader = @import("skills/loader.zig");
pub const presets = @import("skills/presets.zig");
pub const service = @import("skills/service.zig");

pub const SkillRecord = model.SkillRecord;
pub const SkillScope = model.SkillScope;
pub const SkillTrust = model.SkillTrust;
pub const ContentHash = model.ContentHash;
pub const Catalog = model.Catalog;
pub const RenderedCatalog = model.RenderedCatalog;
pub const LoadedSkill = model.LoadedSkill;
pub const RetrieveRequest = model.RetrieveRequest;
pub const SkillHit = model.SkillHit;
pub const MatchField = model.MatchField;
pub const TrustFilter = model.TrustFilter;
pub const Preset = model.Preset;
pub const Service = service.Service;
pub const PRESET_NAMES = model.PRESET_NAMES;

test {
    _ = @import("skills/model.zig");
    _ = @import("skills/engine.zig");
    _ = @import("skills/render.zig");
    _ = @import("skills/lexical.zig");
    _ = @import("skills/frontmatter.zig");
    _ = @import("skills/discovery.zig");
    _ = @import("skills/loader.zig");
    _ = @import("skills/presets.zig");
    _ = @import("skills/service.zig");
}
