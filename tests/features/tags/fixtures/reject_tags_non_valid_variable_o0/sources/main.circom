pragma circom 2.2.3;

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

// A tag takes a variable that holds a signal's value (T2062 at the value).
template Main() {
    signal input x;
    signal output {maxbit} o;
    var v = x;
    o.maxbit = v + 1;
    o <== x;
}

component main = Main();
