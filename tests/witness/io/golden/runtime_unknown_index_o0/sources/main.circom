pragma circom 2.2.3;

// Run-time indexes: reads of signal and variable arrays, writes to variable arrays.
template UnknownIndex() {
    signal input x[4];
    signal input i;
    signal input j;
    signal output a;
    signal output b;
    signal output c;
    a <-- x[i];
    var t[4] = [10, 20, 30, 40];
    t[j] = x[0] + 1;
    b <-- t[i] + t[j];
    var acc = 0;
    for (var k = 0; k < i; k++) {
        acc += x[k] * t[k];
    }
    c <-- acc;
}

component main = UnknownIndex();
