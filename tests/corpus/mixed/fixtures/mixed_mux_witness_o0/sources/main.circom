pragma circom 2.2.3;

// Mux-like selectors: MultiMux1 and a quin selector built from IsEqual components and an unknown-index
// witness read, with functions only the witness computes and a tuple output.

template IsZero() {
    signal input in;
    signal output out;
    signal inv;
    inv <-- in != 0 ? 1 / in : 0;
    out <== -in * inv + 1;
    in * out === 0;
}

template IsEqual() {
    signal input in[2];
    signal output out;
    out <== IsZero()(in[1] - in[0]);
}

template MultiMux1(n) {
    signal input c[n][2];
    signal input s;
    signal output out[n];
    for (var i = 0; i < n; i++) {
        out[i] <== (c[i][1] - c[i][0]) * s + c[i][0];
    }
}

function inverse(x) {
    return x != 0 ? 1 / x : 0;
}

function sumTo(x, n) {
    var acc = 0;
    for (var i = 0; i < n; i++) {
        if (i < x) {
            acc += i;
        }
    }
    return acc;
}

template QuinSelector(n) {
    signal input in[n];
    signal input index;
    signal output out;
    signal output hint;
    signal prods[n];
    component eqs[n];
    var acc = 0;
    for (var i = 0; i < n; i++) {
        eqs[i] = IsEqual();
        eqs[i].in[0] <== i;
        eqs[i].in[1] <== index;
        prods[i] <== eqs[i].out * in[i];
        acc += prods[i];
    }
    out <== acc;
    hint <-- in[index];
}

template Swap() {
    signal input a;
    signal input b;
    signal input s;
    signal output x;
    signal output y;
    x <== (b - a) * s + a;
    y <== (a - b) * s + b;
}

template T(n) {
    signal input c[n][2];
    signal input s;
    signal input values[n];
    signal input index;
    signal output mux[n];
    signal output chosen;
    signal output inv;
    signal output check;
    signal output tri;
    signal output swapped[2];
    signal hint;
    mux <== MultiMux1(n)(c, s);
    (chosen, hint) <== QuinSelector(n)(values, index);
    inv <-- inverse(s);
    check <== inv * s;
    tri <-- sumTo(index, n);
    (swapped[0], swapped[1]) <== Swap()(values[0], values[1], s);
}

component main {public [s]} = T(3);
