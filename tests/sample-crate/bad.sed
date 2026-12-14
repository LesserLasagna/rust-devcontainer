# The deliberately bad variant (tests/run.sh): an unwrap in shipping code,
# which clippy::unwrap_used must refuse.
s/^    text\.trim()\.parse()$/    Ok(text.trim().parse::<u16>().unwrap())/
