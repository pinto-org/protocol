///////////////// Pinto Facet List //////////////////
const facets = [
  "SeasonFacet", // SUN
  "SeasonGettersFacet",
  "GaugeGettersFacet",
  "GaugeFacet",
  "LiquidityWeightFacet",
  "SiloFacet", // SILO
  "SiloRedemptionFacet",
  "OrderedDepositsFacet",
  "ClaimFacet",
  "SiloGettersFacet",
  "WhitelistFacet",
  "ApprovalFacet",
  "BDVFacet",
  "OracleFacet",
  "ConvertFacet", // CONVERT
  "ConvertBatchFacet", // CONVERT BATCH
  "ConvertGettersFacet",
  "PipelineConvertFacet",
  "AutoConvertPolicyFacet",
  "AutoConvertAdminFacet",
  "AutoConvertViewFacet",
  "AutoConvertFacet",
  "MetadataFacet", // METADATA
  "MarketplaceFacet", // MARKET
  "MarketplaceBatchFacet", // MARKETPLACE BATCH
  "FieldFacet", // FIELD
  "DepotFacet", // FARM
  "FarmFacet",
  "TokenFacet",
  "TokenSupportFacet",
  "TractorFacet",
  "PauseFacet", // DIAMOND
  "OwnershipFacet"
];

// Resolve the actual production/mock artifacts, then derive a topological library
// deployment order. Never hand-maintain a second copy of solc linkReferences.
async function getFacetData(artifacts, { mock = false } = {}) {
  const names = [];
  for (const facet of facets) {
    names.push(mock && (await artifacts.artifactExists(`Mock${facet}`)) ? `Mock${facet}` : facet);
  }
  const libraryNames = [];
  const libraryLinks = {};
  const facetLibraries = {};
  const visiting = new Set();
  const visited = new Set();
  const dependencies = (artifact) =>
    Object.entries(artifact.linkReferences).flatMap(([source, libraries]) =>
      Object.keys(libraries).map((name) => `${source}:${name}`)
    );
  async function visitLibrary(name) {
    if (visited.has(name)) return;
    if (visiting.has(name)) throw new Error(`Cyclic library dependency: ${name}`);
    visiting.add(name);
    libraryLinks[name] = dependencies(await artifacts.readArtifact(name));
    for (const dependency of libraryLinks[name]) await visitLibrary(dependency);
    visiting.delete(name);
    visited.add(name);
    libraryNames.push(name);
  }
  for (const facet of names) {
    facetLibraries[facet] = dependencies(await artifacts.readArtifact(facet));
    for (const dependency of facetLibraries[facet]) await visitLibrary(dependency);
  }
  return { facets: names, libraryNames, facetLibraries, libraryLinks };
}

module.exports = { facets, getFacetData };
