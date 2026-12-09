pragma circom 2.2.3;

// A main with inline-array arguments whose template is `parallel` and uses anonymous components, in
// loops and not, some of them `parallel`, an inline array into an anonymous component's input and a
// `parallel` component array. Every argument cell and every input element reaches an output.
template Mul() {
    signal input a;
    signal input b;
    signal output c;
    c <== a * b;
}

template parallel Sq() {
    signal input x;
    signal output y;
    y <== x * x;
}

template Acc(n) {
    signal input in[n];
    signal output out;
    var s = 0;
    for (var i = 0; i < n; i++) s += in[i] * (i + 1);
    out <== s;
}

template parallel T(n, w, k) {
    signal input x[n][2];
    signal input z[n];
    signal output y[n][2];
    signal output p[n];
    signal output q[n];
    signal output r;
    signal output t;
    component sq[n];
    for (var i = 0; i < n; i++) {
        for (var j = 0; j < 2; j++) {
            y[i][j] <== parallel Mul()(x[i][j], w[i][j]);
        }
        sq[i] = parallel Sq();
        sq[i].x <== z[i] + k[i];
        p[i] <== parallel Acc(3)([y[i][0], z[i], w[i][1]]);
        q[i] <== Mul()(sq[i].y, y[i][1] + p[i]);
    }
    r <== Acc(n)(q);
    t <== Sq()(r + k[n]);
}

component main {public [z]} = T(3, [[1, 2], [3, 4], [5, 6]], [7, 8, 9, 10]);
