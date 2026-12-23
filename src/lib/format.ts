export const formatBRL = (cents: number) =>
  (cents / 100).toLocaleString("pt-BR", { style: "currency", currency: "BRL" });

export const formatBRLNumber = (v: number) =>
  v.toLocaleString("pt-BR", { style: "currency", currency: "BRL" });

// SQL DATE is a calendar date, not a UTC timestamp. Never shift it by timezone.
export const formatDateOnly = (value: string | null | undefined): string => {
  if (!value) return "";
  const match = /^(\d{4})-(\d{2})-(\d{2})$/.exec(value);
  return match ? `${match[3]}/${match[2]}/${match[1]}` : value;
};

export const slugify = (s: string) =>
  s
    .toLowerCase()
    .normalize("NFD")
    .replace(/[\u0300-\u036f]/g, "")
    .replace(/[^a-z0-9]+/g, "-")
    .replace(/(^-|-$)/g, "")
    .slice(0, 60);

export const discountPct = (orig: number, promo: number) =>
  orig > 0 && promo < orig ? Math.round((1 - promo / orig) * 100) : 0;
