pragma circom 2.2.3;

// Every operator on run-time operands, including shift amounts that are negative as field
// elements or at least 254, signed comparisons and the integer operators on large residues.
template Operators() {
    signal input x;
    signal input y;
    signal output o[28];
    var a = x;
    var b = y;
    o[0] <-- a << b;
    o[1] <-- a >> b;
    o[2] <-- a | b;
    o[3] <-- a & b;
    o[4] <-- a ^ b;
    o[5] <-- ~a;
    o[6] <-- a \ b;
    o[7] <-- a % b;
    o[8] <-- a ** b;
    o[9] <-- a && b;
    o[10] <-- a || b;
    o[11] <-- !a;
    o[12] <-- a < b;
    o[13] <-- a <= b;
    o[14] <-- a > b;
    o[15] <-- a >= b;
    o[16] <-- a == b;
    o[17] <-- a != b;
    o[18] <-- b << a;
    o[19] <-- b >> a;
    o[20] <-- a << 3;
    o[21] <-- a >> 250;
    o[22] <-- -a;
    o[23] <-- a / b;
    o[24] <-- ~b ^ (a | 5);
    o[25] <-- (a < b) ? a - b : b - a;
    o[26] <-- !(a == 0 || b != 0) + (a && !b) * 2;
    o[27] <-- (a + b) * (a - b) \ 7 + (a ** 3) % 1000;
}

component main = Operators();
