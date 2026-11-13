pragma circom 2.2.3;

// Compound assignments, increments and decrements on run-time values, in a template and a function.
function mix(a, b) {
    var v = a;
    v <<= 2;
    v |= b;
    v ^= 0xff;
    v &= 0xfffff;
    v >>= 1;
    v \= 3;
    v %= 1000003;
    v **= 2;
    v -= b;
    v *= a;
    v += 7;
    v /= 2;
    v--;
    v -= 1;
    return v;
}

template Compound() {
    signal input a;
    signal input b;
    signal output o[6];
    var v = a;
    v += b;
    o[0] <-- v;
    v *= b;
    o[1] <-- v;
    v++;
    o[2] <-- v;
    v -= a ** 2;
    o[3] <-- v;
    o[4] <-- mix(a, b);
    var w = b;
    w <<= a;
    w >>= 1;
    o[5] <-- w;
}

component main = Compound();
