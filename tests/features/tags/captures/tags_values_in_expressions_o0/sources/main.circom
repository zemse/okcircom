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

// Tag values in conditions, array sizes, template arguments and inline switches.
template Cond(n) {
    signal input a;
    signal output {maxbit} o;
    if (n > 2) {
        o.maxbit = n;
    } else {
        o.maxbit = 2;
    }
    o <== a;
}

template Use() {
    signal input {maxbit} in;
    signal output out;
    signal acc[in.maxbit];
    var total = 0;
    for (var i = 0; i < in.maxbit; i++) {
        acc[i] <== in * i;
        total += i;
    }
    component s = Src(in.maxbit);
    s.a <== acc[in.maxbit - 1];
    out <== s.o + total;
}

template Main() {
    signal input x;
    signal output o;
    component c1 = Cond(1);
    component c2 = Cond(5);
    c1.a <== x;
    c2.a <== x;
    var k = 1;
    signal pick;
    pick <== k == 1 ? c2.o : x;
    component u1 = Use();
    component u2 = Use();
    u1.in <== c1.o;
    u2.in <== pick;
    o <== u1.out + u2.out;
}

component main = Main();
