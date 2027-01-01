struct Level {
    font: f64,
    least: [f64; 2],
    widest_text: f64,
}

const LEVELS: [Level; 3] = [
    Level { font: 23., least: [198., 74.], widest_text: 300. },
    Level { font: 18., least: [158., 56.], widest_text: 250. },
    Level { font: 16., least: [129., 46.], widest_text: 220. },
];
const LINE_HEIGHT: f64 = 1.35;
const SIDE_ROOM: f64 = 42.;

fn level(depth: usize) -> &'static Level {
    &LEVELS[depth.min(LEVELS.len() - 1)]
}

pub fn heading_size(depth: usize) -> f64 {
    level(depth).font
}

fn advance(c: char) -> f64 {
    match c {
        '\u{300}'..='\u{36f}' | '\u{64b}'..='\u{65f}' | '\u{200b}'..='\u{200f}' | '\u{fe00}'..='\u{fe0f}' => 0.,
        ' ' => 0.2,
        'i' | 'I' | 'j' | 'l' | '|' | '!' | '\'' | '`' | '.' | ',' | ':' | ';' => 0.36,
        'f' | 'r' | 't' | 'J' | '(' | ')' | '[' | ']' | '{' | '}' | '-' | '_' | '*' | '/' | '\\' | '"' => 0.5,
        'm' | 'w' | 'M' | 'W' => 1.1,
        'a'..='z' => 0.64,
        'A'..='Z' => 0.82,
        '0'..='9' => 0.69,
        '\0'..='\u{7f}' => 0.88,
        '\u{80}'..='\u{5ff}' => 1.1,
        '\u{600}'..='\u{6ff}' => 0.95,
        '\u{1f1e6}'..='\u{1f1ff}' => 0.7,
        _ => 1.35,
    }
}

pub(super) fn size(heading: &str, depth: usize) -> [f64; 2] {
    let Level { font, least, widest_text } = *level(depth);
    let (mut lines, mut widest) = (0_usize, 0_f64);
    for paragraph in heading.split('\n') {
        let mut line = 0.;
        lines += 1;
        for word in paragraph.split_inclusive([' ', '-']) {
            let wide = word.chars().map(advance).sum::<f64>() * font;
            if line > 0. && line + wide > widest_text {
                lines += 1;
                line = 0.;
            }
            line += wide;
            while line > widest_text {
                lines += 1;
                line -= widest_text;
                widest = widest_text;
            }
            widest = widest.max(line);
        }
    }
    let extra = (lines - 1) as f64 * (font * LINE_HEIGHT).ceil();
    [least[0].max((widest + SIDE_ROOM).ceil()), least[1] + extra]
}
