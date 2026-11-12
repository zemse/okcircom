pragma circom 2.2.3;

// Inline arrays as variable values: initializers, nested rows, whole-row copies and signal elements.
template ArrayLiteralValues() {
    signal input a;
    signal input b;
    signal output o[3];
    var v[3] = [1, 2, 3];
    var m[2][3] = [[4, 5, 6], [7, 8, 9]];
    var r[3] = m[1];
    var s[2] = [a, b * 2];
    o[0] <== a * v[1] + m[0][2];
    o[1] <== s[0] * s[1] + r[2];
    o[2] <== b * r[0] - v[2];
}

component main = ArrayLiteralValues();
