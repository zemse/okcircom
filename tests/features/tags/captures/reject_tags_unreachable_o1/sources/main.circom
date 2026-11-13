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

template Main() {
    signal input x;
    signal output {maxbit} o;
    if (x == 0) {
        o.maxbit = 1;
    }
    o <== x;
}

component main = Main();
