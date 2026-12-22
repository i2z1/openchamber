import { z } from 'zod';

import { LOCALES, getLocaleDirection, type Locale } from '@/lib/i18n/runtime';

export const EXTRA_WALKTHROUGH_LANGUAGES = ['ru'] as const;

type ExtraWalkthroughLanguage = (typeof EXTRA_WALKTHROUGH_LANGUAGES)[number];

export type WalkthroughLanguage = Locale | ExtraWalkthroughLanguage;

export const WALKTHROUGH_LANGUAGES: readonly WalkthroughLanguage[] = [...LOCALES, ...EXTRA_WALKTHROUGH_LANGUAGES];

const WALKTHROUGH_LANGUAGE_TAGS: readonly string[] = WALKTHROUGH_LANGUAGES;

const EXTRA_LANGUAGE_LABELS = { ru: 'Русский' } as const satisfies Record<ExtraWalkthroughLanguage, string>;

const EXTRA_LANGUAGE_TAGS: readonly string[] = EXTRA_WALKTHROUGH_LANGUAGES;

const isExtraWalkthroughLanguage = (language: WalkthroughLanguage): language is ExtraWalkthroughLanguage =>
  EXTRA_LANGUAGE_TAGS.includes(language);

const isKnownTag = (tag: string): tag is WalkthroughLanguage => WALKTHROUGH_LANGUAGE_TAGS.includes(tag);

export const isWalkthroughLanguage = (value: string | null | undefined): value is WalkthroughLanguage => {
  const parsed = z.string().safeParse(value);
  return parsed.success && isKnownTag(parsed.data);
};

export const walkthroughLanguageLabelText = (
  language: WalkthroughLanguage,
  localeLabel: (locale: Locale) => string,
): string => (isExtraWalkthroughLanguage(language) ? EXTRA_LANGUAGE_LABELS[language] : localeLabel(language));

export const walkthroughLanguageDirection = (language: WalkthroughLanguage): 'ltr' | 'rtl' =>
  isExtraWalkthroughLanguage(language) ? 'ltr' : getLocaleDirection(language);

const LANGUAGES_BY_TAG = new Map<string, WalkthroughLanguage>(
  WALKTHROUGH_LANGUAGES.map((language): [string, WalkthroughLanguage] => [language.toLowerCase(), language])
);
const FIRST_LANGUAGE_BY_BASE = new Map<string, WalkthroughLanguage>();
for (const language of WALKTHROUGH_LANGUAGES) {
  const base = language.toLowerCase().split('-')[0];
  if (!FIRST_LANGUAGE_BY_BASE.has(base)) FIRST_LANGUAGE_BY_BASE.set(base, language);
}

export const firstWalkthroughLanguage = (candidates: readonly string[]): WalkthroughLanguage | undefined => {
  for (const candidate of candidates) {
    const normalized = candidate.toLowerCase().replace(/_/g, '-');
    const exact = LANGUAGES_BY_TAG.get(normalized);
    if (exact) return exact;
    const base = FIRST_LANGUAGE_BY_BASE.get(normalized.split('-')[0]);
    if (base) return base;
  }
  return undefined;
};

type LanguageStorage = { getItem(key: string): string | null; setItem(key: string, value: string): void };

const PERSISTED_LANGUAGE_STORAGE_KEY = 'openchamber.walkthrough.language.v1';

const defaultLanguageStorage = (): LanguageStorage | undefined => {
  try {
    return globalThis.window?.localStorage;
  } catch {
    return undefined;
  }
};

export const readPersistedWalkthroughLanguage = (
  storage: LanguageStorage | undefined = defaultLanguageStorage(),
): WalkthroughLanguage | undefined => {
  let raw: string | null;
  try {
    raw = storage?.getItem(PERSISTED_LANGUAGE_STORAGE_KEY) ?? null;
  } catch {
    return undefined;
  }
  let value: unknown;
  try {
    value = raw === null ? undefined : JSON.parse(raw);
  } catch {
    return undefined;
  }
  const parsed = z.string().safeParse(value);
  return parsed.success && isKnownTag(parsed.data) ? parsed.data : undefined;
};

export const persistWalkthroughLanguage = (
  language: WalkthroughLanguage,
  storage: LanguageStorage | undefined = defaultLanguageStorage(),
): void => {
  if (!storage) return;
  try {
    storage.setItem(PERSISTED_LANGUAGE_STORAGE_KEY, JSON.stringify(language));
  } catch {
    return;
  }
};
