// Russian is a partial locale by design. The walkthrough language picker
// offers every locale the interface ships, and `ru` was added so the walkthrough
// prose can be generated in Russian — not to translate the interface. Any key
// missing from this dictionary falls back to the English one in `formatMessage`
// (`dictionary[key] ?? enDict[key] ?? key`), so a partial catalog is safe at
// runtime. A full catalog would also have to satisfy the upstream message
// parity tests; until someone volunteers that translation, this file carries
// only the labels the language pickers themselves show.
//
// Typed as `Record<string, string>` rather than the exhaustive
// `Record<I18nKey, string>` the other locale files use: a partial record would
// not type-check against every English key.
export const dict: Record<string, string> = {
  'common.language.english': 'Английский',
  'common.language.german': 'Немецкий',
  'common.language.french': 'Французский',
  'common.language.dutch': 'Нидерландский',
  'common.language.simplifiedChinese': 'Китайский (упрощённый)',
  'common.language.traditionalChinese': 'Китайский (традиционный)',
  'common.language.ukrainian': 'Украинский',
  'common.language.spanish': 'Испанский',
  'common.language.brazilianPortuguese': 'Португальский (Бразилия)',
  'common.language.korean': 'Корейский',
  'common.language.polish': 'Польский',
  'common.language.japanese': 'Японский',
  'common.language.turkish': 'Турецкий',
  'common.language.arabic': 'Арабский',
  'common.language.hebrew': 'Иврит',
  'common.language.russian': 'Русский',
};
