pragma circom 2.2.3;

template IsZero() {
    signal input in;
    signal output {binary} out;
    signal inv;
    inv <-- in != 0 ? 1 / in : 0;
    out <== -in * inv + 1;
    in * out === 0;
}

template Src(n) {
    signal input a;
    signal output {maxbit} o;
    o.maxbit = n;
    o <== a + n;
}

template Bound() {
    signal input {maxbit} in;
    signal output {maxbit} out;
    out.maxbit = in.maxbit + 1;
    out <== in * in.maxbit;
}

// Inputs assigned under an unknown condition while their component waits for a tagged input.
template Mix() {
    signal input plain;
    signal input {maxbit} tagged;
    signal output o;
    o <== plain + tagged * tagged.maxbit;
}

template Main() {
    signal input x;
    signal output o;
    component s = Src(9);
    s.a <== x;
    component m = Mix();
    if (x == 0) {
        m.plain <-- 1;
    } else {
        m.plain <-- 2;
    }
    m.tagged <== s.o;
    o <== m.o;
}

component main = Main();
