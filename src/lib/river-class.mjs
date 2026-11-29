const numerals = ['I', 'II', 'III', 'IV', 'V', 'VI'];

export function classNumbers(label) {
  return (String(label ?? '').toUpperCase().match(/\b(?:VI|IV|III|II|I|V|[1-6])\b/g) ?? [])
    .map(value => numerals.includes(value) ? numerals.indexOf(value) + 1 : Number(value));
}

export function romanClassLabel(label) {
  return label?.replace(/\b[1-6]\b/g, value => numerals[Number(value) - 1]).replace(/[-−]/g, '–') ?? label;
}

export function guideClasses(post) {
  const tagged = (post.legacy_categories || []).filter(slug => /^class-[1-6]$/.test(slug));
  const described = classNumbers(post.class_label);
  const min = Number(post.class_min || post.class_max || (described.length && Math.min(...described)));
  const max = Number(post.class_max || post.class_min || (described.length && Math.max(...described)));
  const fromRange = numerals.flatMap((_, index) => index + 1 >= min && index + 1 <= max ? ['class-' + (index + 1)] : []);
  return [...new Set([...tagged, ...fromRange])].sort();
}

export function classCategoryName(slug, spanish = false) {
  const match = /^class-([1-6])$/.exec(slug);
  return match ? `${spanish ? 'Clase' : 'Class'} ${numerals[Number(match[1]) - 1]}` : undefined;
}
