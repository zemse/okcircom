pragma circom 2.1.0;

// Inline switches with an unknown condition over arrays with a call arm, stored whole into a variable or
// a signal array and read through an unknown index, instantiated for each input value.
function g(k) {
    var r[3] = [1, 2, 3];
    return [r[k], k, 2];
}

template CallFirst() {
    signal input a;
    signal output o;
    var v[3] = a > 1 ? g(1) : [4, 5, 6];
    o <-- v[a];
}

template CallBoth() {
    signal input a;
    signal output o;
    var v[3] = a > 1 ? g(1) : g(2);
    o <-- v[a] + v[1];
}

template CallSecond() {
    signal input a;
    signal output o;
    var v[3] = a > 1 ? [4, 5, 6] : g(2);
    o <-- v[a] * 3 + v[2];
}

template Nested() {
    signal input a;
    signal output o;
    var u[3] = [3, 1, 4];
    var v[3] = a > 1 ? g(2) : (a > 0 ? [7, 8, 9] : g(0));
    var w[3] = a > 1 ? u : (a > 0 ? [7, 8, 9] : g(0));
    o <-- v[a] + w[a] * 10 + w[0];
}

template Row() {
    signal input a;
    signal output o;
    var m[2][2];
    m[1] = a > 1 ? [a, a + 1] : [8, 9];
    var n[2][3];
    n[1] = a > 1 ? g(2) : [8, 9, 7];
    o <-- m[1][a % 2] + m[a % 2][1] + n[1][a];
}

template SignalArray() {
    signal input a;
    signal output o;
    signal s[3];
    s <-- a > 1 ? g(1) : [4, 5, 6];
    signal t[3];
    t <-- a > 1 ? g(2) : (a > 0 ? [7, 8, 9] : g(0));
    o <-- s[0] + s[1] * 2 + s[2] * 3 + t[0] * 5 + t[1] * 7 + t[2] * 11;
}

template Main() {
    signal input a[3];
    signal output o[6][3];
    component c0[3];
    component c1[3];
    component c2[3];
    component c3[3];
    component c4[3];
    component c5[3];
    for (var i = 0; i < 3; i++) {
        c0[i] = CallFirst();
        c0[i].a <== a[i];
        o[0][i] <== c0[i].o;
        c1[i] = CallBoth();
        c1[i].a <== a[i];
        o[1][i] <== c1[i].o;
        c2[i] = CallSecond();
        c2[i].a <== a[i];
        o[2][i] <== c2[i].o;
        c3[i] = Nested();
        c3[i].a <== a[i];
        o[3][i] <== c3[i].o;
        c4[i] = Row();
        c4[i].a <== a[i];
        o[4][i] <== c4[i].o;
        c5[i] = SignalArray();
        c5[i].a <== a[i];
        o[5][i] <== c5[i].o;
    }
}

component main = Main();
