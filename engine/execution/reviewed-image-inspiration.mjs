import { reviewedImageServices } from './reviewed-image-studio.mjs';

const source = Object.freeze({
  id: 'handraw-style', author: 'yang0', repository: 'https://github.com/yang0/handraw-style',
  revision: '50998b094866e22007001161bca12c892a3796b1', license: 'MIT',
});
const maximumHits = 20;

export function checkedInspirationSearch(input) {
  if (!input || typeof input !== 'object' || Array.isArray(input) ||
      Object.keys(input).some(key => !['query', 'category', 'limit'].includes(key))) {
    throw new Error('Choose a query and category from the bundled prompt library');
  }
  const { query = '', category, limit = 8 } = input;
  if (typeof query !== 'string' || query.length > 256 ||
      (category !== undefined && (typeof category !== 'string' || !category.trim() || category.length > 120)) ||
      !Number.isInteger(limit) || limit < 1 || limit > maximumHits) {
    throw new Error('Invalid search in the bundled prompt library');
  }
  return { query, limit, ...(category === undefined ? {} : { category }) };
}

export function imageInspirationServices(context, search) {
  let find;
  const invalid = () => { throw new Error('The original inspiration search returned invalid prompt metadata'); };
  reviewedImageServices(context, { imageLimits: { maxImageBytes: 1 } }, tool => {
    if (tool.name !== 'find_inspiration') return () => {};
    if (find || typeof tool.execute !== 'function') return invalid();
    find = tool;
    return () => { find = undefined; };
  });

  return async () => {
    if (!find) return invalid();
    const result = await find.execute({ ...search, source: source.id }, {});
    if (!Number.isInteger(result?.total) || result.total < 0 || result.total > 2000 ||
        !Array.isArray(result.hits) || result.hits.length !== Math.min(result.total, search.limit)) return invalid();
    const ids = new Set();
    const hits = result.hits.map(hit => {
      if (hit?.sourceId !== source.id || typeof hit.id !== 'string' || !/^[a-zA-Z0-9_-]{1,96}$/.test(hit.id) || ids.has(hit.id) ||
          typeof hit.title !== 'string' || !hit.title || hit.title.length > 240 ||
          typeof hit.category !== 'string' || !hit.category || hit.category.length > 120 ||
          typeof hit.prompt !== 'string' || !hit.prompt || hit.prompt.length > 8000) return invalid();
      ids.add(hit.id);
      const { id, title, category, prompt } = hit;
      return { id, title, category, prompt };
    });
    return { schemaVersion: 1, source, total: result.total, hits };
  };
}
