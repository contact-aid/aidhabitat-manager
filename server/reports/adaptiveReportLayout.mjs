import { StandardFonts, rgb } from 'pdf-lib';
import { printableMobilityAidsForReport } from './mobilityAids.mjs';

export const REPORT_ORANGE = rgb(237 / 255, 152 / 255, 68 / 255);
const black = rgb(0, 0, 0);
const white = rgb(1, 1, 1);

function printable(text, font) {
  return [...String(text ?? '')].map(char => {
    if (char === '\n' || char === '\r') return char;
    try { font.encodeText(char); return char; }
    catch { return `[U+${char.codePointAt(0).toString(16).toUpperCase()}]`; }
  }).join('');
}

// Measure rendered glyphs rather than a character quota. Preserve paragraph
// boundaries and split an exceptionally long word so it cannot cross a border.
export function wrapReportLines(text, font, size, width) {
  if (!(width > 0 && size > 0)) throw new TypeError('Invalid text geometry');
  const lines = [];
  for (const paragraph of printable(text, font).replace(/\r\n?/g, '\n').split('\n')) {
    let current = '';
    for (const word of paragraph.split(/\s+/u).filter(Boolean)) {
      const candidate = current ? `${current} ${word}` : word;
      if (font.widthOfTextAtSize(candidate, size) <= width) { current = candidate; continue; }
      if (current) lines.push(current);
      current = '';
      for (const char of word) {
        if (current && font.widthOfTextAtSize(current + char, size) > width) {
          lines.push(current); current = '';
        }
        current += char;
      }
    }
    lines.push(current);
  }
  return lines;
}

export function drawReportFrame(page, title, font, { bottom = 42.4, top = 793 } = {}) {
  const x = 31.1;
  const width = page.getWidth() - x - 31.2;
  page.drawRectangle({ x, y: bottom, width, height: top - bottom, borderWidth: 0.55, borderColor: REPORT_ORANGE });
  const label = printable(title, font);
  const textWidth = font.widthOfTextAtSize(label, 13);
  page.drawRectangle({ x: 38, y: top - 7, width: textWidth + 12, height: 17, color: white });
  page.drawText(label, { x: 42, y: top - 5, size: 13, font, color: black });
}

// Apply after page deletions on the canonical document. Each flow owns a page
// object, so inserting earlier continuations cannot invalidate later anchors.
export async function drawPaginatedReportText(pdfDoc, { page, text, title, x = 42, width = 510, yTop, bottom = 54, size = 11, lineHeight = 13.5 }) {
  const font = await pdfDoc.embedFont(StandardFonts.Helvetica);
  const bold = await pdfDoc.embedFont(StandardFonts.HelveticaBold);
  const lines = wrapReportLines(text, font, size, width);
  let capacity = Math.floor((yTop - size - bottom) / lineHeight) + 1;
  if (capacity < 1) throw new Error('Text area cannot hold a line');
  let offset = 0;
  let current = page;
  let added = 0;
  let top = yTop;
  while (offset < lines.length) {
    const count = Math.min(capacity, lines.length - offset);
    for (let i = 0; i < count; i++) {
      if (lines[offset + i]) current.drawText(lines[offset + i], {
        x, y: top - size - i * lineHeight, size, font, color: black,
      });
    }
    offset += count;
    if (offset >= lines.length) break;
    const index = pdfDoc.getPages().findIndex(p => p.ref === current.ref);
    current = pdfDoc.insertPage(index + 1, [page.getWidth(), page.getHeight()]);
    drawReportFrame(current, `${title} (suite)`, bold);
    top = 775;
    capacity = Math.floor((top - size - bottom) / lineHeight) + 1;
    added++;
  }
  return { addedPages: added, lines: lines.length, firstPageCapacity: Math.floor((yTop - size - bottom) / lineHeight) + 1 };
}

export function reportOccupants(patient = {}) {
  const stored = Array.isArray(patient.occupants) ? patient.occupants : [];
  const countValue = Number(patient.numberPeople);
  const count = Math.min(3, Math.max(1, Number.isInteger(countValue) && countValue > 0 ? countValue : stored.length || (patient.secondFirstName || patient.secondLastName ? 2 : 1)));
  const occupants = Array.from({ length: count }, (_, index) => {
    const fallback = index === 0 ? {
      firstName: patient.firstName, lastName: patient.lastName,
      birthDate: patient.birthDate ?? patient.birthDateMr,
      dependenceTxt: patient.dependenceTxt,
      apa: patient.apa, apaGir: patient.apaGir ?? patient.gir, apaDetails: patient.apaDetails,
      invalidity: patient.invalidity, invalidityTxt: patient.invalidityTxt, invalidityDetails: patient.invalidityDetails,
    } : index === 1 ? {
      firstName: patient.secondFirstName, lastName: patient.secondLastName,
      birthDate: patient.birthDateMme,
    } : {};
    // An explicitly empty occupant field is authoritative.
    return { ...fallback, ...(stored[index] ?? {}) };
  });
  // Legacy imports may keep two given names in the dossier's primary field.
  // Project their identities for display without moving health/admin data.
  const normalized = value => String(value ?? '').trim().replace(/\s+/g, ' ').toLowerCase();
  const unnamed = occupant => !normalized(occupant.firstName) && !normalized(occupant.lastName);
  if (unnamed(occupants[0])) {
    occupants[0] = { ...occupants[0], firstName: patient.firstName, lastName: patient.lastName };
  }
  if (occupants[1] && unnamed(occupants[1]) && (patient.secondFirstName || patient.secondLastName)) {
    occupants[1] = { ...occupants[1], firstName: patient.secondFirstName, lastName: patient.secondLastName };
  }
  const joint = /^([A-Za-zÀ-ÖØ-öø-ÿŒœ]+(?:[-’'][A-Za-zÀ-ÖØ-öø-ÿŒœ]+)*)\s+(?:et|&)\s+([A-Za-zÀ-ÖØ-öø-ÿŒœ]+(?:[-’'][A-Za-zÀ-ÖØ-öø-ÿŒœ]+)*)$/iu.exec(String(patient.firstName ?? '').trim());
  const surname = String(patient.lastName ?? '').trim();
  if (occupants.length === 2 && joint && surname &&
      normalized(joint[1]) !== normalized(joint[2]) &&
      normalized(occupants[0].firstName) === normalized(patient.firstName) &&
      normalized(occupants[0].lastName) === normalized(surname) &&
      !/\s+(?:et|&)\s+/iu.test(surname) &&
      (!normalized(occupants[1].firstName) || normalized(occupants[1].firstName) === normalized(joint[2])) &&
      (!normalized(occupants[1].lastName) || normalized(occupants[1].lastName) === normalized(surname))) {
    occupants[0] = { ...occupants[0], firstName: joint[1], lastName: surname };
    occupants[1] = { ...occupants[1], firstName: joint[2], lastName: surname };
  }
  return occupants;
}

const enabled = value => [true, 1, '1', 'true'].includes(value);

// Only affirmative occupant statuses contribute; stale details after unchecking
// a box must not reappear. The primary legacy fields remain a fallback.
export function reportOccupantStatuses(patient = {}) {
  const apa = [], mdph = [];
  for (const [index, occupant] of reportOccupants(patient).entries()) {
    const label = `Occupant ${index + 1}`;
    const gir = String(occupant.apaGir ?? occupant.gir ?? '').trim().replace(/^GIR\s*/i, '');
    const apaDetails = String(occupant.apaDetails ?? '').trim();
    const invalidityDetails = String(occupant.invalidityDetails ?? '').trim();
    if (enabled(occupant.apa)) apa.push(`${label} ${gir && gir.toLowerCase() !== 'non' ? `GIR ${gir}` : 'Oui'}${apaDetails ? ` : ${apaDetails}` : ''}`);
    if (enabled(occupant.invalidity)) mdph.push(`${label} ${String(occupant.invalidityTxt ?? '').trim() || 'Oui'}${invalidityDetails ? ` : ${invalidityDetails}` : ''}`);
  }
  return { apa: apa.join(', '), mdph: mdph.join(', ') };
}

// One line per occupant receiving home help. `primaryDisplay` is the value
// already resolved for the main beneficiary (« Oui », « Non » or the details);
// a single-person household keeps it as is, without an occupant label.
export function reportHomeHelp(patient = {}, primaryDisplay = 'Non') {
  const occupants = reportOccupants(patient);
  if (occupants.length === 1) return primaryDisplay;
  const lines = occupants.flatMap((occupant, index) => {
    const display = index === 0 ? primaryDisplay
      : enabled(occupant.homeHelp) ? occupant.homeHelpTxt : 'Non';
    if (display === 'Non') return [];
    return [`Occupant ${index + 1} : ${String(display ?? '').replace(/\s+/g, ' ').trim() || 'Oui'}`];
  });
  return lines.join('\n') || 'Non';
}

export async function drawBeneficiaryOccupants(pdfDoc, page, patient, view, { primaryMobilityAppendix = false } = {}) {
  const regular = await pdfDoc.embedFont(StandardFonts.Helvetica);
  const bold = await pdfDoc.embedFont(StandardFonts.HelveticaBold);
  // Replace only the beneficiary frame, keeping all following blocks fixed.
  page.drawRectangle({ x: 29, y: 516, width: 538, height: 292, color: white });
  drawReportFrame(page, 'Renseignements sur le bénéficiaire', bold, { bottom: 517.5, top: 793.8 });
  const occupants = reportOccupants(patient);
  const columns = [
    { x: 42, width: 61, label: '' },
    { x: 107, width: 111, label: 'Nom' },
    { x: 223, width: 107, label: 'Prénom' },
    { x: 335, width: 91, label: 'Date de naissance' },
    { x: 431, width: 124, label: 'Dépendance' },
  ];
  for (const col of columns) if (col.label) page.drawText(col.label, { x: col.x + (col.width - bold.widthOfTextAtSize(col.label, 9)) / 2, y: 765, size: 9, font: bold });
  let y = 744;
  const details = [];
  for (const [index, occupant] of occupants.entries()) {
    const iso = String(occupant.birthDate ?? '');
    const date = /^(\d{4})-(\d{2})-(\d{2})/.exec(iso);
    const maidenName = String(occupant.maidenName ?? '').replace(/\s+/g, ' ').trim().toUpperCase();
    const lastName = String(occupant.lastName ?? '').trim().toUpperCase();
    const birthNameLine = maidenName ? `${occupant.gender === 'Homme' ? 'né' : 'née'} ${maidenName}` : '';
    const values = [`Occupant ${index + 1}`, birthNameLine ? `${lastName}\n${birthNameLine}` : lastName, occupant.firstName ?? '', date ? `${date[3]}/${date[2]}/${date[1]}` : iso,
      printableMobilityAidsForReport(occupant.dependenceTxt, regular)];
    const cells = values.map((value, i) => wrapReportLines(value, regular, 9, columns[i].width));
    const rowLines = Math.min(2, Math.max(...cells.map(cell => cell.length)));
    if (cells.some((cell, col) => cell.length > 2 && !(index === 0 && col === 4 && primaryMobilityAppendix))) details.push(values.join(' | '));
    for (const [i, lines] of cells.entries()) {
      let displayed = lines.length > 2 ? [lines[0], index === 0 && i === 4 && primaryMobilityAppendix ? 'Voir annexe mobilité' : 'Voir suite'] : lines;
      if (i === 1 && birthNameLine) {
        // Reserve one line for each name. Long names are kept in full in
        // the continuation above; no row may collide with the next occupant
        // or the fixed administrative block, even with three occupants.
        displayed = [lastName, birthNameLine].map((text, line) => {
          const size = line === 1 ? 8 : 9;
          const wrapped = wrapReportLines(text, regular, size, columns[i].width);
          if (wrapped.length <= 1) return wrapped[0];
          let first = wrapped[0];
          while (regular.widthOfTextAtSize(`${first}…`, size) > columns[i].width) first = first.slice(0, -1);
          return `${first.trimEnd()}…`;
        });
      }
      for (const [line, value] of displayed.entries()) if (value) {
        const size = i === 1 && birthNameLine && line === 1 ? 8 : 9;
        page.drawText(value, {
          x: columns[i].x + (i === 0 ? 0 : (columns[i].width - regular.widthOfTextAtSize(value, size)) / 2), y: y - line * 11, size, font: i === 0 ? bold : regular,
        });
      }
    }
    y -= rowLines * 11 + 8;

  }
  // At most three ordinary occupant rows leave ample room for all statuses.
  // A long dependency remains readable in a dedicated continuation rather
  // than consuming the lower labels or silently truncating its source value.
  y = 660;
  function text(value, baseline = y) { page.drawText(printable(value, regular), { x: 42, y: baseline, size: 10, font: regular }); }
  function options(items, selected) {
    let x = 42;
    for (const [label, key] of items) {
      const labelWidth = regular.widthOfTextAtSize(label, 10);
      if (x + labelWidth + 32 > 552) { x = 42; y -= 18; }
      page.drawText(label, { x, y, size: 10, font: regular });
      const boxX = x + labelWidth + 8;
      page.drawRectangle({ x: boxX, y: y - 1, width: 9, height: 9, borderWidth: .5, borderColor: black });
      if (selected === key) {
        page.drawLine({ start: { x: boxX + 1, y: y + 3 }, end: { x: boxX + 4, y: y }, thickness: 1 });
        page.drawLine({ start: { x: boxX + 4, y: y }, end: { x: boxX + 8, y: y + 7 }, thickness: 1 });
      }
      x = boxX + 24;
    }
  }
  options([['Célibataire', 'Célibataire'], ['En concubinage', 'En concubinage'], ['Marié(e)', 'Mariée'], ['Pacsé', 'Pacsé'], ['Veuf(ve)', 'Veufve'], ['Divorcé(e)', 'Divorcée']], view.familySituationNormalized);
  y -= 22; text('Statut d’occupation :');
  y -= 20; options([['Propriétaire', 'Propriétaire'], ['Locataire', 'Locataire'], ['Usufruitier(e)', 'Usufruitiere']], view.occupationStatusNormalized);
  const statuses = reportOccupantStatuses(patient);
  function statusText(label, value) {
    const full = `${label} : ${value || 'Non'}`;
    const lines = wrapReportLines(full, regular, 9, 510);
    if (lines.length > 2) details.push(full);
    for (const [i, line] of (lines.length > 2 ? [lines[0], 'Voir suite'] : lines).entries()) {
      page.drawText(line, { x: 42, y: y - i * 11, size: 9, font: regular });
    }
  }
  y -= 22; statusText('Bénéficiaire APA', statuses.apa);
  y -= 22; statusText('Reconnaissance d’invalidité MDPH', statuses.mdph);
  y -= 22;
  const help = `Aide à domicile : ${reportHomeHelp(patient, view.homeHelpDisplay)}`;
  let helpLines = wrapReportLines(help, regular, 10, 510);
  // Three lines fit above the frame border. Beyond that, keep one shortened
  // line per occupant so nobody disappears, with the full text in the
  // continuation.
  if (helpLines.length > 3) {
    details.push(help);
    const perOccupant = help.split('\n').map(line => wrapReportLines(line, regular, 10, 440));
    helpLines = occupants.length === 1 ? [helpLines[0], 'Voir suite']
      : perOccupant.map(lines => lines.length > 1 ? `${lines[0]}… (voir suite)` : lines[0]);
  }
  for (const [i, line] of helpLines.entries()) text(line, y - i * 12);
  return details.join('\n\n');
}

export async function drawTrustedPerson(pdfDoc, page, patient = {}) {
  const font = await pdfDoc.embedFont(StandardFonts.Helvetica);
  page.drawRectangle({x:34,y:339,width:526,height:137,color:white});
  const text = (value,y) => page.drawText(printable(value,font),{x:42,y,size:10,font});
  text(`Téléphone : ${patient.phone ?? ''}`,457);
  text(`Mail : ${patient.email ?? ''}`,433);
  text('Personne de confiance à contacter :',409);
  const trusted = patient.trustedPerson ?? {};
  const name = String(trusted.name ?? '').replace(/\s+/g,' ').trim();
  let lines = wrapReportLines(name,font,10,510);
  // 100 characters fit two lines even with wide glyphs. If word wrapping
  // wastes that space, use glyph wrapping instead of shrinking or clipping.
  if (name.length <= 100 && lines.length > 2) {
    lines = []; let line = '';
    for (const char of printable(name,font)) {
      if(font.widthOfTextAtSize(line+char,10)>510) {lines.push(line);line='';}
      line += char;
    }
    if(line) lines.push(line);
  }
  const overflow = lines.length > 2;
  for (const [i,line] of (overflow ? [lines[0],'Voir suite des renseignements sur les occupants'] : lines).entries()) text(line,393-i*12);
  text(`Téléphone : ${trusted.phone ?? ''}`,361);
  text(`Mail : ${trusted.email ?? ''}`,343);
  return overflow ? `Personne de confiance à contacter : ${name}` : '';
}
